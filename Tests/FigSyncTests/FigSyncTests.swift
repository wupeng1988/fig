import CryptoKit
import Foundation
import Testing
@testable import FigCore
@testable import FigWeChatSource
@testable import FigSync

// MARK: - Fixture

struct SyncFixture {
    let root: URL
    let accountID: String
    let accountDir: URL
    let dbRoot: URL
    let archiveDir: URL
    let account: WeChatAccount

    init(accountID: String = "wxid_self_1234") throws {
        self.root = FileManager.default.temporaryDirectory.appendingPathComponent("fig-sync-\(UUID().uuidString)", isDirectory: true)
        self.accountID = accountID
        self.accountDir = root.appendingPathComponent(accountID, isDirectory: true)
        self.dbRoot = accountDir.appendingPathComponent("db_storage", isDirectory: true)
        self.archiveDir = root.appendingPathComponent("figdata/accounts/\(accountID)", isDirectory: true)
        try FileManager.default.createDirectory(at: dbRoot.appendingPathComponent("message"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbRoot.appendingPathComponent("session"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dbRoot.appendingPathComponent("contact"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: accountDir.appendingPathComponent("msg"), withIntermediateDirectories: true)
        self.account = WeChatAccount(accountID: accountID, accountDirectory: accountDir, dbStorageDirectory: dbRoot, sourceDBRoot: dbRoot)
        try createBaseSchema()
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }

    private func createBaseSchema() throws {
        let sessionDB = try SQLiteDatabase(path: dbRoot.appendingPathComponent("session/session.db"))
        try sessionDB.executeScript("""
        CREATE TABLE SessionTable(
          username TEXT PRIMARY KEY, type INTEGER, unread_count INTEGER, is_hidden INTEGER,
          summary TEXT, draft TEXT, last_timestamp INTEGER, sort_timestamp INTEGER,
          last_msg_type INTEGER, last_msg_sub_type INTEGER, last_msg_sender TEXT,
          last_sender_display_name TEXT
        );
        """)
        sessionDB.close()

        let contactDB = try SQLiteDatabase(path: dbRoot.appendingPathComponent("contact/contact.db"))
        try contactDB.executeScript("""
        CREATE TABLE contact(
          username TEXT PRIMARY KEY, nick_name TEXT, remark TEXT, alias TEXT, local_type INTEGER,
          description TEXT, head_img_md5 TEXT, remark_quan_pin TEXT, pin_yin_initial TEXT
        );
        """)
        contactDB.close()

        let msgDB = try SQLiteDatabase(path: dbRoot.appendingPathComponent("message/message_0.db"))
        try msgDB.executeScript("CREATE TABLE Name2Id(user_name TEXT PRIMARY KEY);")
        try msgDB.execute("INSERT INTO Name2Id(rowid, user_name) VALUES (1, ?)", [.text("wxid_self")])
        try msgDB.execute("INSERT INTO Name2Id(rowid, user_name) VALUES (2, ?)", [.text("wxid_friend")])
        msgDB.close()
    }

    func addSession(username: String, type: Int64 = 0, summary: String = "", lastTS: Int64, sortTS: Int64, hidden: Bool = false) throws {
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("session/session.db"))
        defer { db.close() }
        try db.execute(
            """
            INSERT INTO SessionTable(username, type, unread_count, is_hidden, summary, draft,
              last_timestamp, sort_timestamp, last_msg_type, last_msg_sub_type, last_msg_sender, last_sender_display_name)
            VALUES (?, ?, 0, ?, ?, '', ?, ?, 1, 0, '', '')
            """,
            [.text(username), .integer(type), .integer(hidden ? 1 : 0), .text(summary), .integer(lastTS), .integer(sortTS)]
        )
    }

    func addContact(username: String, nick: String = "", remark: String = "", localType: Int64 = 1) throws {
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("contact/contact.db"))
        defer { db.close() }
        try db.execute(
            "INSERT OR REPLACE INTO contact(username, nick_name, remark, alias, local_type, description, head_img_md5, remark_quan_pin, pin_yin_initial) VALUES (?, ?, ?, '', ?, '', '', '', '')",
            [.text(username), .text(nick), .text(remark), .integer(localType)]
        )
    }

    func ensureMessageTable(for username: String) throws -> String {
        let table = SourceReader.tableName(for: username)
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("message/message_0.db"))
        defer { db.close() }
        if try !db.tableExists(table) {
            try db.executeScript("""
            CREATE TABLE \(table)(
              local_id INTEGER PRIMARY KEY, server_id INTEGER, local_type INTEGER, sort_seq INTEGER,
              real_sender_id INTEGER, create_time INTEGER, status INTEGER, upload_status INTEGER,
              download_status INTEGER, server_seq INTEGER, origin_source INTEGER, source TEXT,
              message_content TEXT, compress_content TEXT, packed_info_data BLOB,
              WCDB_CT_message_content INTEGER
            );
            """)
        }
        return table
    }

    func insertMessage(
        username: String, localID: Int64, serverID: Int64 = 0, rawType: Int64 = 1, sortSeq: Int64,
        realSenderID: Int64 = 2, createTime: Int64? = nil, content: String,
        compress: String? = nil, packed: Data? = nil, ct: Int64 = 0, source: String? = nil
    ) throws {
        let table = try ensureMessageTable(for: username)
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("message/message_0.db"))
        defer { db.close() }
        if try db.tableExists(table) {
            try db.execute(
                """
                INSERT OR REPLACE INTO \(table)(local_id, server_id, local_type, sort_seq, real_sender_id,
                  create_time, status, upload_status, download_status, server_seq, origin_source, source,
                  message_content, compress_content, packed_info_data, WCDB_CT_message_content)
                VALUES (?, ?, ?, ?, ?, ?, 3, 0, 0, 0, 0, ?, ?, ?, ?, ?)
                """,
                [
                    .integer(localID), .integer(serverID), .integer(rawType), .integer(sortSeq),
                    .integer(realSenderID), .integer(createTime ?? sortSeq / 1000),
                    source.map { .text($0) } ?? .null, .text(content),
                    compress.map { .text($0) } ?? .null, packed.map { .blob($0) } ?? .null, .integer(ct),
                ]
            )
        }
    }

    func insertMessageBlob(
        username: String, localID: Int64, rawType: Int64, sortSeq: Int64, blob: Data, ct: Int64 = 4
    ) throws {
        let table = try ensureMessageTable(for: username)
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("message/message_0.db"))
        defer { db.close() }
        try db.execute(
            """
            INSERT OR REPLACE INTO \(table)(local_id, server_id, local_type, sort_seq, real_sender_id,
              create_time, status, upload_status, download_status, server_seq, origin_source, source,
              message_content, compress_content, packed_info_data, WCDB_CT_message_content)
            VALUES (?, 0, ?, ?, 2, ?, 3, 0, 0, 0, 0, NULL, ?, NULL, NULL, ?)
            """,
            [.integer(localID), .integer(rawType), .integer(sortSeq), .integer(sortSeq / 1000), .blob(blob), .integer(ct)]
        )
    }

    func ensureAvatarTable() throws {
        let dir = dbRoot.appendingPathComponent("head_image", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try SQLiteDatabase(path: dir.appendingPathComponent("head_image.db"))
        try db.executeScript("CREATE TABLE IF NOT EXISTS head_image(username TEXT PRIMARY KEY, md5 TEXT, image_buffer BLOB, update_time INTEGER);")
        db.close()
    }

    func addAvatar(username: String, data: Data, md5: String = "md5") throws {
        try ensureAvatarTable()
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("head_image/head_image.db"))
        defer { db.close() }
        try db.execute(
            "INSERT OR REPLACE INTO head_image(username, md5, image_buffer, update_time) VALUES (?, ?, ?, 100)",
            [.text(username), .text(md5), .blob(data)]
        )
    }

    func deleteMessage(username: String, localID: Int64) throws {
        let table = SourceReader.tableName(for: username)
        let db = try SQLiteDatabase(path: dbRoot.appendingPathComponent("message/message_0.db"))
        defer { db.close() }
        try db.execute("DELETE FROM \(table) WHERE local_id = ?", [.integer(localID)])
    }

    func sync(options: SyncOptions = SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: true), wxCli: WxCliTool? = nil) throws -> SyncReport {
        let engine = try SyncEngine(account: account, archiveDirectory: archiveDir, sourceRoot: dbRoot, wxCli: wxCli)
        defer { engine.store.db.close() }
        return try engine.sync(options: options)
    }
}

// MARK: - Decoder tests

@Test func decoderHandlesTextAndTypeSplitting() {
    let decoder = MessageDecoder(selfUsername: "wxid_self")
    let row = SourceMessageRow(
        conversationUsername: "wxid_friend", sourceDB: "message_0.db",
        sourceTable: "Msg_x", localID: 1, serverID: "10", sortSeq: 1000, createTime: 1,
        rawType: 1, senderUsername: "wxid_friend", rawStatus: 3, rawUploadStatus: 0,
        rawDownloadStatus: 0, contentText: "你好", contentBlob: nil, compressContent: nil,
        packedInfo: nil, rawSource: nil, extraJSON: "{}"
    )
    let decoded = decoder.decode(row)
    #expect(decoded.category == MessageCategory.text)
    #expect(decoded.searchText == "你好")
    #expect(decoded.direction == "incoming")
    #expect(decoded.payloadJSON.contains("你好"))

    // 49 << 32 | 6 => 文件类型
    let fileType: Int64 = (6 << 32) | 49
    #expect(Int64(UInt64(bitPattern: fileType) & 0xFFFF_FFFF) == 49)
    #expect(Int64(UInt64(bitPattern: fileType) >> 32) == 6)
}

@Test func decoderImageVideoVoiceSticker() {
    let decoder = MessageDecoder(selfUsername: "wxid_self")
    func makeRow(type: Int64, content: String) -> SourceMessageRow {
        SourceMessageRow(
            conversationUsername: "wxid_friend", sourceDB: "message_0.db", sourceTable: "Msg_x",
            localID: 1, serverID: "99", sortSeq: 1, createTime: 1, rawType: type,
            senderUsername: "wxid_friend", rawStatus: 3, rawUploadStatus: 0, rawDownloadStatus: 0,
            contentText: content, contentBlob: nil, compressContent: nil, packedInfo: nil,
            rawSource: nil, extraJSON: "{}"
        )
    }

    let image = decoder.decode(makeRow(type: 3, content: #"<msg><img md5="abc123" cdnthumbwidth="100" cdnthumbheight="50" aeskey="k"/></msg>"#))
    #expect(image.category == MessageCategory.image)
    #expect(image.payloadJSON.contains("abc123"))
    #expect(image.attachments.first?.kind == "image")
    #expect(image.attachments.first?.extraJSON.contains("abc123") == true)
    #expect(image.attachments.first?.width == 100)

    let video = decoder.decode(makeRow(type: 43, content: #"<msg><videomsg md5="vid123" playlength="12" length="34567"/></msg>"#))
    #expect(video.category == MessageCategory.video)
    #expect(video.attachments.first?.kind == "video")
    #expect(video.attachments.first?.durationMs == 12)

    let voice = decoder.decode(makeRow(type: 34, content: #"<msg><voicemsg voicelength="5000" length="1234" endflag="1"/></msg>"#))
    #expect(voice.category == MessageCategory.voice)
    #expect(voice.attachments.first?.kind == "voice")
    #expect(voice.attachments.first?.durationMs == 5000)

    let sticker = decoder.decode(makeRow(type: 47, content: #"<msg><emoji md5="emo123" len="100"/></msg>"#))
    #expect(sticker.category == MessageCategory.sticker)
    #expect(sticker.attachments.first?.kind == "sticker")
}

@Test func decoderAppMessagesAndSystem() {
    let decoder = MessageDecoder(selfUsername: "wxid_self")
    func makeRow(type: Int64, content: String) -> SourceMessageRow {
        SourceMessageRow(
            conversationUsername: "wxid_friend", sourceDB: "message_0.db", sourceTable: "Msg_x",
            localID: 1, serverID: "99", sortSeq: 1, createTime: 1, rawType: type,
            senderUsername: "wxid_friend", rawStatus: 3, rawUploadStatus: 0, rawDownloadStatus: 0,
            contentText: content, contentBlob: nil, compressContent: nil, packedInfo: nil,
            rawSource: nil, extraJSON: "{}"
        )
    }

    let fileXML = """
    <msg><appmsg appid="wx1"><title>report.pdf</title><des></des><type>6</type><appattach><totallen>2048</totallen><attachid>@cdn_xxx</attachid><fileext>pdf</fileext><aeskey>aa</aeskey></appattach><md5>filemd5</md5></appmsg></msg>
    """
    let file = decoder.decode(makeRow(type: (6 << 32) | 49, content: fileXML))
    #expect(file.category == MessageCategory.file)
    #expect(file.searchText == "report.pdf")
    #expect(file.attachments.first?.originalName == "report.pdf")
    #expect(file.attachments.first?.size == 2048)
    #expect(file.attachments.first?.mime == "application/pdf")

    let linkXML = """
    <msg><appmsg><title>一篇文章</title><des>摘要内容</des><url>https://example.com/a</url><type>5</type></appmsg></msg>
    """
    let link = decoder.decode(makeRow(type: (5 << 32) | 49, content: linkXML))
    #expect(link.category == MessageCategory.link)
    #expect(link.searchText.contains("一篇文章"))
    #expect(link.searchText.contains("摘要内容"))
    #expect(link.payloadJSON.contains("https://example.com/a"))

    let patXML = #"<msg><appmsg><title>张三 拍了拍 李四</title><type>62</type></appmsg></msg>"#
    let pat = decoder.decode(makeRow(type: (62 << 32) | 49, content: patXML))
    #expect(pat.category == MessageCategory.system)

    let revoked = decoder.decode(makeRow(type: 10002, content: #"<sysmsg type="revokemsg"><revokemsg><replacemsg><![CDATA[你撤回了一条消息]]></replacemsg></revokemsg></sysmsg>"#))
    #expect(revoked.category == MessageCategory.revoke)
    #expect(revoked.searchText.contains("你撤回了一条消息"))

    let system = decoder.decode(makeRow(type: 10000, content: "对方已通过你的朋友验证"))
    #expect(system.category == MessageCategory.system)
    #expect(system.searchText == "对方已通过你的朋友验证")

    let location = decoder.decode(makeRow(type: 48, content: #"<msg><location x="1.2" y="3.4" label="北京市" poiname="天安门"/></msg>"#))
    #expect(location.category == MessageCategory.card)
    #expect(location.searchText.contains("天安门"))

    let card = decoder.decode(makeRow(type: 42, content: #"<msg username="wxid_x" nickname="小王" />"#))
    #expect(card.category == MessageCategory.card)
    #expect(card.searchText.contains("小王"))

    let unknown = decoder.decode(makeRow(type: 99999, content: "binary"))
    #expect(unknown.category == MessageCategory.unknown)
    #expect(unknown.status == "unknown_type")
    #expect(unknown.payloadJSON.contains("99999"))
}

@Test func decoderOutgoingDirection() {
    let decoder = MessageDecoder(selfUsername: "wxid_self")
    let row = SourceMessageRow(
        conversationUsername: "wxid_friend", sourceDB: "message_0.db", sourceTable: "Msg_x",
        localID: 1, serverID: "1", sortSeq: 1, createTime: 1, rawType: 1,
        senderUsername: "wxid_self", rawStatus: 3, rawUploadStatus: 0, rawDownloadStatus: 0,
        contentText: "hi", contentBlob: nil, compressContent: nil, packedInfo: nil,
        rawSource: nil, extraJSON: "{}"
    )
    #expect(decoder.decode(row).direction == "outgoing")
}

// MARK: - Source reader / zstd

@Test func sourceReaderDecodesPlainAndZstdContent() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    try fixture.addContact(username: "wxid_friend", nick: "好友", remark: "备注")
    try fixture.addSession(username: "wxid_friend", summary: "hi", lastTS: 2000, sortTS: 2000)
    let xml = #"<msg><img md5="abc" cdnthumbwidth="10" cdnthumbheight="20"/></msg>"#
    let zstdBase64 = "KLUv/SRCEQIAPG1zZz48aW1nIG1kNT0iYWJjIiBjZG50aHVtYndpZHRoPSIxMCIgY2RudGh1bWJoZWlnaHQ9IjIwIi8+PC9tc2c+ss/iCg=="
    let compressed = Data(base64Encoded: zstdBase64)!
    #expect(Zstd.decompress(compressed).flatMap { String(data: $0, encoding: .utf8) } == xml)

    try fixture.insertMessageBlob(username: "wxid_friend", localID: 1, rawType: 3, sortSeq: 1000, blob: compressed, ct: 4)
    try fixture.insertMessage(username: "wxid_friend", localID: 2, rawType: 1, sortSeq: 2000, content: "plain text")

    let reader = SourceReader(dbRoot: fixture.dbRoot)
    let sessions = try reader.readSessions()
    #expect(sessions.count == 1)
    #expect(sessions.first?.username == "wxid_friend")
    #expect(sessions.first?.summary == "hi")
    let contacts = try reader.readContacts()
    #expect(contacts.first?.displayName == "备注")
    let rows = try reader.readMessages(for: "wxid_friend")
    #expect(rows.count == 2)
    #expect(rows[0].contentText == xml)
    #expect(rows[0].contentBlob == compressed)
    #expect(rows[1].contentText == "plain text")
    #expect(rows[0].senderUsername == "wxid_friend")
}

// MARK: - Sync engine

@Test func syncEngineEndToEndIncrementalAndAppendOnly() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友", remark: "老朋友")
    try fixture.addSession(username: friend, summary: "第一条", lastTS: 3000, sortTS: 3000)
    try fixture.insertMessage(username: friend, localID: 1, serverID: 101, rawType: 1, sortSeq: 1000, content: "第一条")
    try fixture.insertMessage(username: friend, localID: 2, serverID: 102, rawType: 1, sortSeq: 2000, realSenderID: 1, content: "第二条回复")
    try fixture.insertMessage(username: friend, localID: 3, rawType: 999, sortSeq: 3000, content: "未知类型")

    var report = try fixture.sync()
    #expect(report.conversationsSynced == 1)
    #expect(report.messagesSeen == 3)
    #expect(report.messagesInserted == 3)
    #expect(report.messagesUpdated == 0)

    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    #expect(try store.conversations().count == 1)
    #expect(try store.conversation(username: friend)?.displayName == "老朋友")
    let messages = try store.allMessages(conversationID: try #require(try store.conversation(username: friend)?.id))
    #expect(messages.count == 3)
    #expect(messages[0].searchText == "第一条")
    #expect(messages[1].direction == "outgoing")
    #expect(messages[2].category == "unknown")
    #expect(messages[2].status == "unknown_type")
    let hits = try store.search(query: "第一条")
    #expect(hits.count == 1)

    // 第二次同步：无新消息
    report = try fixture.sync()
    #expect(report.messagesSeen == 0)
    #expect(report.messagesInserted == 0)

    // 新增一条消息
    try fixture.insertMessage(username: friend, localID: 4, serverID: 104, rawType: 1, sortSeq: 4000, content: "第四条新消息")
    report = try fixture.sync()
    #expect(report.messagesSeen == 1)
    #expect(report.messagesInserted == 1)
    #expect(try store.totalMessageCount() == 4)

    // 微信侧删除：fig 仍保留（append-only）
    try fixture.deleteMessage(username: friend, localID: 4)
    report = try fixture.sync()
    #expect(report.messagesSeen == 0)
    #expect(try store.totalMessageCount() == 4)
}

@Test func officialAccountsExcludedByDefaultAndCanBeEnabled() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let official = "gh_123456"
    try fixture.addContact(username: official, nick: "某公众号")
    try fixture.addSession(username: official, lastTS: 1000, sortTS: 1000)
    try fixture.insertMessage(username: official, localID: 1, rawType: 1, sortSeq: 1000, content: "公众号文章")

    var report = try fixture.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: false))
    #expect(report.conversationsTotal == 0)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let conv = try #require(try store.conversation(username: official))
    #expect(conv.included == false)
    #expect(try store.totalMessageCount() == 0)

    report = try fixture.sync(options: SyncOptions(includeOfficialAccounts: true, rescanOverlapSeconds: 0, resolveMedia: false))
    #expect(report.conversationsTotal == 1)
    #expect(report.messagesInserted == 1)
    #expect(try store.totalMessageCount() == 1)
}

@Test func weComUsersIncludedByDefaultAndCanBeDisabled() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let wecom = "25984983770513391@openim"
    try fixture.addContact(username: wecom, nick: "企微联系人", remark: "企微备注")
    try fixture.addSession(username: wecom, lastTS: 1500, sortTS: 1500)
    try fixture.insertMessage(username: wecom, localID: 1, rawType: 1, sortSeq: 1500, content: "企业微信消息")

    // 关闭开关：不同步企业微信用户会话，但仍记录会话为未包含
    var report = try fixture.sync(options: SyncOptions(includeOfficialAccounts: false, includeWeComUsers: false, rescanOverlapSeconds: 0, resolveMedia: false))
    #expect(report.conversationsTotal == 0)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let conv = try #require(try store.conversation(username: wecom))
    #expect(conv.kind == "openim")
    #expect(conv.displayName == "企微备注")
    #expect(conv.included == false)
    #expect(try store.totalMessageCount() == 0)

    // 默认开启：不传 includeWeComUsers 时同步企业微信用户会话
    report = try fixture.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: false))
    #expect(report.conversationsTotal == 1)
    #expect(report.messagesInserted == 1)
    #expect(try store.totalMessageCount() == 1)
    #expect(try store.conversation(username: wecom)?.included == true)
}

@Test func syncEngineResolvesImageAndFileAttachmentsIntoCAS() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 2000, sortTS: 2000)

    // 图片：通过 hardlink.db 映射到 attach 目录中的普通 jpg（无需解密）
    let md5 = "489e4abc65c50d09a2b7d762b0ac6f02"
    let dir2Name = "c7ebe42d8686b5d97b20f1951e529d3d"
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(dir2Name)/2026-04/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let imgData = Data([0xFF, 0xD8, 0xFF, 0xD9, 1, 2, 3, 4])
    try imgData.write(to: imgDir.appendingPathComponent("photo.jpg"))

    let hardlinkURL = fixture.dbRoot.appendingPathComponent("hardlink/hardlink.db")
    try FileManager.default.createDirectory(at: hardlinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let hardlinkDB = try SQLiteDatabase(path: hardlinkURL)
    try hardlinkDB.executeScript("""
    CREATE TABLE image_hardlink_info_v4(md5_hash INTEGER, md5 TEXT, type INTEGER, file_name TEXT, file_size INTEGER, modify_time INTEGER, dir1 INTEGER, dir2 INTEGER, _rowid_ INTEGER PRIMARY KEY ASC, extra_buffer BLOB);
    CREATE TABLE dir2id(username TEXT PRIMARY KEY);
    """)
    try hardlinkDB.execute("INSERT INTO dir2id(rowid, username) VALUES (1, '2026-04')")
    try hardlinkDB.execute("INSERT INTO dir2id(rowid, username) VALUES (2, ?)", [.text(dir2Name)])
    // 微信实际目录：msg/attach/<dir1=会话hash>/<dir2=年月>/Img/<file_name>
    try hardlinkDB.execute(
        "INSERT INTO image_hardlink_info_v4(md5, type, file_name, file_size, dir1, dir2) VALUES (?, 2, 'photo.jpg', ?, 2, 1)",
        [.text(md5), .integer(Int64(imgData.count))]
    )
    hardlinkDB.close()

    // 文件：msg/file 下的普通文件
    let fileDir = fixture.accountDir.appendingPathComponent("msg/file/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
    let fileData = Data("hello attachment".utf8)
    try fileData.write(to: fileDir.appendingPathComponent("report.txt"))

    let imageXML = "<msg><img md5=\"\(md5)\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    let fileXML = "<msg><appmsg><title>report.txt</title><type>6</type><appattach><totallen>16</totallen><attachid>@cdn_x</attachid><fileext>txt</fileext></appattach><md5>filemd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: 1000, content: imageXML)
    try fixture.insertMessage(username: friend, localID: 2, rawType: (6 << 32) | 49, sortSeq: 2000, content: fileXML)
    // 缺失的语音文件
    try fixture.insertMessage(username: friend, localID: 3, rawType: 34, sortSeq: 3000, content: #"<msg><voicemsg voicelength="1000"/></msg>"#)

    let report = try fixture.sync()
    #expect(report.messagesInserted == 3)
    #expect(report.attachmentsStored == 2)
    #expect(report.attachmentsMissing == 1)

    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let messages = try store.allMessages(conversationID: convID)
    let imageAttachment = try #require(messages[0].attachments.first)
    #expect(imageAttachment.kind == "image")
    #expect(imageAttachment.status == "present")
    #expect(imageAttachment.mime == "image/jpeg")
    let storedImage = try Data(contentsOf: store.media.url(for: try #require(imageAttachment.storedRelPath)))
    #expect(storedImage == imgData)

    let fileAttachment = try #require(messages[1].attachments.first)
    #expect(fileAttachment.kind == "file")
    #expect(fileAttachment.status == "present")
    #expect(fileAttachment.originalName == "report.txt")
    let storedFile = try Data(contentsOf: store.media.url(for: try #require(fileAttachment.storedRelPath)))
    #expect(storedFile == fileData)

    let voiceAttachment = try #require(messages[2].attachments.first)
    #expect(voiceAttachment.kind == "voice")
    #expect(voiceAttachment.status == "missing")
}

@Test func syncEngineWithEncryptedArchiveDatabase() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    try fixture.insertMessage(username: friend, localID: 1, rawType: 1, sortSeq: 1000, content: "加密数据库消息")

    let engine = try SyncEngine(account: fixture.account, archiveDirectory: fixture.archiveDir, sourceRoot: fixture.dbRoot, wxCli: nil, password: "secret123")
    let report = try engine.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: false))
    #expect(report.messagesInserted == 1)
    #expect(try engine.store.search(query: "加密数据库").count == 1)
    engine.store.db.close()

    let dbURL = FigPaths.databaseURL(accountDirectory: fixture.archiveDir)
    #expect(AccountEncryption.isEncrypted(databaseURL: dbURL))
    #expect(throws: Error.self) { _ = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir) }
    let reopened = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir, password: "secret123")
    #expect(try reopened.totalMessageCount() == 1)
    reopened.db.close()
}

@Test func sourcePreparerReturnsPlaintextSourceDirectly() async throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let root = try await SourcePreparer.prepareSourceRoot(for: fixture.account, wxCli: nil)
    #expect(root.standardizedFileURL.path == fixture.dbRoot.standardizedFileURL.path)
}

#if canImport(CoreText)
import CoreText
import ImageIO

private func makeTextImage(text: String, to url: URL, width: Int = 800, height: Int = 240) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw FigError.io("无法创建位图上下文")
    }
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 84, nil)
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]
    let attrString = NSAttributedString(string: text, attributes: attrs)
    let line = CTLineCreateWithAttributedString(attrString)
    ctx.textPosition = CGPoint(x: 30, y: 90)
    CTLineDraw(line, ctx)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        throw FigError.io("无法创建 PNG")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { throw FigError.io("PNG 写入失败") }
}

@Test func imageOCRRecognizesTextAndUpdatesSearch() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fig-ocr-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let png = dir.appendingPathComponent("text.png")
    try makeTextImage(text: "HELLO FIG 2026", to: png)
    let recognized = ImageOCRService.recognizeText(in: png)
    #expect(recognized?.uppercased().contains("HELLO") == true, "OCR 结果：\(recognized ?? "nil")")

    let accountDir = dir.appendingPathComponent("account")
    let store = try ArchiveStore(accountID: "acct", accountDirectory: accountDir)
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    let stored = try store.media.storeFile(at: png)
    let attachment = FigCore.Attachment(kind: "image", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, mime: "image/png", status: "present")
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: 1, sortSeq: 1000, createTime: 1000, rawType: 3, contentHash: "h")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [attachment]))
    let report = PostProcessor.run(store: store, voiceEnabled: false, ocrEnabled: true)
    #expect(report.ocrImages == 1)
    let updated = try store.attachments(messageID: try #require(store.db.queryOne("SELECT id FROM message LIMIT 1")?.int64(0)).self)
    _ = updated
    #expect(try store.search(query: "HELLO").count == 1)
    store.db.close()
}
#endif

@Test func locateSelfNicknameFromContactDB() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fig-nick-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dbURL = dir.appendingPathComponent("contact.db")
    let db = try SQLiteDatabase(path: dbURL)
    try db.executeScript("CREATE TABLE contact(username TEXT PRIMARY KEY, nick_name TEXT, remark TEXT);")
    try db.execute("INSERT INTO contact(username, nick_name, remark) VALUES ('wxid_self', '我的昵称', '')")
    db.close()
    #expect(WeChatAccountLocator.selfNickname(accountID: "wxid_self_1234", contactDBURL: dbURL) == "我的昵称")

    let db2 = try SQLiteDatabase(path: dbURL)
    try db2.execute("UPDATE contact SET remark = '备注名' WHERE username = 'wxid_self'")
    db2.close()
    #expect(WeChatAccountLocator.selfNickname(accountID: "wxid_self_1234", contactDBURL: dbURL) == "备注名")
}

@Test func crossAccountNicknameLookupUsesNickNameOnly() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fig-nick2-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let dbURL = dir.appendingPathComponent("contact.db")
    let db = try SQLiteDatabase(path: dbURL)
    try db.executeScript("CREATE TABLE contact(username TEXT PRIMARY KEY, nick_name TEXT, remark TEXT);")
    try db.execute("INSERT INTO contact(username, nick_name, remark) VALUES ('wxid_target', '真实昵称', '对方给我的备注')")
    db.close()
    #expect(WeChatAccountLocator.nicknameFromContactDB(contactDBURL: dbURL, username: "wxid_target") == "真实昵称")
    #expect(WeChatAccountLocator.nicknameFromContactDB(contactDBURL: dbURL, username: "wxid_missing") == nil)
}


@Test func syncEngineSyncsAvatarsToConversationAndContact() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    let group = "12345@chatroom"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    try fixture.addSession(username: group, type: 2, lastTS: 2000, sortTS: 2000)
    try fixture.insertMessage(username: friend, localID: 1, rawType: 1, sortSeq: 1000, content: "hi")
    let friendAvatar = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5])
    let groupAvatar = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 8, 7, 6])
    try fixture.addAvatar(username: friend, data: friendAvatar)
    try fixture.addAvatar(username: group, data: groupAvatar)

    let report = try fixture.sync()
    #expect(report.messagesInserted >= 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let friendConv = try #require(try store.conversation(username: friend))
    #expect(friendConv.avatarSha256 == MediaStore.sha256Hex(friendAvatar))
    let groupConv = try #require(try store.conversation(username: group))
    #expect(groupConv.avatarSha256 == MediaStore.sha256Hex(groupAvatar))
    let convID = friendConv.id
    let msg = try #require(try store.allMessages(conversationID: convID).first)
    #expect(msg.category == "text")
    // 联系人头像
    let row = try #require(try store.db.queryOne("SELECT avatar_sha256 FROM contact WHERE username = ?", [.text(friend)]))
    #expect(row.string(0) == MediaStore.sha256Hex(friendAvatar))
    #expect(try store.avatarSha(for: friend) == MediaStore.sha256Hex(friendAvatar))
    // CAS 文件存在且内容正确
    let rel = MediaStore.relativePath(hash: MediaStore.sha256Hex(friendAvatar), ext: "jpg")
    let stored = try Data(contentsOf: store.media.url(for: rel))
    #expect(stored == friendAvatar)
}


@Test func syncRetriesPreviouslyMissingAttachments() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 2000, sortTS: 2000)
    let fileXML = "<msg><appmsg><title>late-file.txt</title><type>6</type><appattach><totallen>11</totallen><attachid>@cdn_y</attachid><fileext>txt</fileext></appattach><md5>latefilemd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: (6 << 32) | 49, sortSeq: 1000, content: fileXML)

    // 首次同步时文件尚未下载 -> 附件 missing
    var report = try fixture.sync()
    #expect(report.messagesInserted == 1)
    #expect(report.attachmentsMissing == 1)
    #expect(report.attachmentsRecovered == 0)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "missing")

    // 之后文件出现在微信 msg/file 目录；再次同步应重试并恢复
    let fileDir = fixture.accountDir.appendingPathComponent("msg/file/2026-02", isDirectory: true)
    try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
    let fileData = Data("hello retry".utf8)
    try fileData.write(to: fileDir.appendingPathComponent("late-file.txt"))

    report = try fixture.sync()
    #expect(report.messagesInserted == 0)
    #expect(report.attachmentsRetried >= 1)
    #expect(report.attachmentsRecovered == 1)
    att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.storedRelPath != nil)
    let stored = try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath)))
    #expect(stored == fileData)
}

@Test func syncResolvesDuplicateNamedFilesBySize() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let fileData = Data("0123456789abcdef".utf8) // 16 bytes
    let fileDir = fixture.accountDir.appendingPathComponent("msg/file/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
    try fileData.write(to: fileDir.appendingPathComponent("report(2).txt"))
    try Data("other".utf8).write(to: fileDir.appendingPathComponent("report(3).txt"))
    let fileXML = "<msg><appmsg><title>report.txt</title><type>6</type><appattach><totallen>16</totallen><attachid>@cdn_z</attachid><fileext>txt</fileext></appattach><md5>dupfilemd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: (6 << 32) | 49, sortSeq: 1000, content: fileXML)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msg = try #require(try store.allMessages(conversationID: convID).first)
    let att = try #require(msg.attachments.first)
    #expect(att.status == "present")
    #expect(att.originalName == "report.txt")
    let stored = try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath)))
    #expect(stored == fileData)
}

@Test func syncRepairsCorruptPresentImage() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let md5 = "489e4abc65c50d09a2b7d762b0ac6f02"
    let dir2Name = "c7ebe42d8686b5d97b20f1951e529d3d"
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(dir2Name)/2026-04/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let goodImage = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4])
    try goodImage.write(to: imgDir.appendingPathComponent("photo.jpg"))
    let hardlinkURL = fixture.dbRoot.appendingPathComponent("hardlink/hardlink.db")
    try FileManager.default.createDirectory(at: hardlinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let hdb = try SQLiteDatabase(path: hardlinkURL)
    try hdb.executeScript("""
    CREATE TABLE image_hardlink_info_v4(md5_hash INTEGER, md5 TEXT, type INTEGER, file_name TEXT, file_size INTEGER, modify_time INTEGER, dir1 INTEGER, dir2 INTEGER, _rowid_ INTEGER PRIMARY KEY ASC, extra_buffer BLOB);
    CREATE TABLE dir2id(username TEXT PRIMARY KEY);
    """)
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (1, '2026-04')")
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (2, ?)", [.text(dir2Name)])
    try hdb.execute("INSERT INTO image_hardlink_info_v4(md5, type, file_name, file_size, dir1, dir2) VALUES (?, 2, 'photo.jpg', ?, 2, 1)", [.text(md5), .integer(Int64(goodImage.count))])
    hdb.close()
    let imageXML = "<msg><img md5=\"\(md5)\" length=\"8\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: 1000, content: imageXML)

    var report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    let casURL = store.media.url(for: try #require(att.storedRelPath))
    #expect(try Data(contentsOf: casURL) == goodImage)

    // 模拟历史版本写入的损坏图片（非 PNG/JPEG 数据）
    try Data([0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0C]).write(to: casURL)
    report = try fixture.sync()
    #expect(report.attachmentsRecovered >= 1)
    att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(try Data(contentsOf: casURL) == goodImage)
}


@Test func decoderGroupPrefixedImageXML() {
    let decoder = MessageDecoder(selfUsername: "wxid_self")
    let xml = "wxid_abc123:\n<?xml version=\"1.0\"?>\n<msg><img md5=\"7076dc0d589ceb4346fb82170802421c\" length=\"365635\" cdnthumbwidth=\"183\" cdnthumbheight=\"410\"/></msg>"
    let row = SourceMessageRow(
        conversationUsername: "123@chatroom", sourceDB: "message_0.db", sourceTable: "Msg_x",
        localID: 74, serverID: "1", sortSeq: 1, createTime: 1, rawType: 3,
        senderUsername: "wxid_abc123", rawStatus: 3, rawUploadStatus: 0, rawDownloadStatus: 0,
        contentText: xml, contentBlob: nil, compressContent: nil, packedInfo: nil,
        rawSource: nil, extraJSON: "{}"
    )
    let decoded = decoder.decode(row)
    #expect(decoded.category == MessageCategory.image)
    #expect(decoded.payloadJSON.contains("7076dc0d589ceb4346fb82170802421c"))
    #expect(decoded.attachments.first?.kind == "image")
    #expect(decoded.attachments.first?.size == 365635)
    #expect(decoded.attachments.first?.extraJSON.contains("7076dc0d589ceb4346fb82170802421c") == true)
}

private func makeFakeWxCli(in dir: URL) throws -> WxCliTool {
    let script = dir.appendingPathComponent("fake-wx-cli.sh")
    let body = """
    #!/bin/sh
    out=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then shift; out="$1"; fi
      shift
    done
    printf '\\377\\330\\377\\340FAKEJPEG' > "$out"
    exit 0
    """
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return WxCliTool(executable: script)!
}

@Test func syncGroupPrefixedImageResolvesViaHardlink() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let group = "12345@chatroom"
    try fixture.addContact(username: group, nick: "测试群", localType: 2)
    try fixture.addSession(username: group, type: 2, lastTS: 1000, sortTS: 1000)
    let md5 = "7076dc0d589ceb4346fb82170802421c"
    let convHash = Insecure.MD5.hash(data: Data(group.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-10/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let imgData = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4])
    try imgData.write(to: imgDir.appendingPathComponent("photo.jpg"))
    let hardlinkURL = fixture.dbRoot.appendingPathComponent("hardlink/hardlink.db")
    try FileManager.default.createDirectory(at: hardlinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let hdb = try SQLiteDatabase(path: hardlinkURL)
    try hdb.executeScript("""
    CREATE TABLE image_hardlink_info_v4(md5_hash INTEGER, md5 TEXT, type INTEGER, file_name TEXT, file_size INTEGER, modify_time INTEGER, dir1 INTEGER, dir2 INTEGER, _rowid_ INTEGER PRIMARY KEY ASC, extra_buffer BLOB);
    CREATE TABLE dir2id(username TEXT PRIMARY KEY);
    """)
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (1, ?)", [.text(convHash)])
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (2, '2026-10')")
    try hdb.execute("INSERT INTO image_hardlink_info_v4(md5, type, file_name, file_size, dir1, dir2) VALUES (?, 2, 'photo.jpg', ?, 2, 1)", [.text(md5), .integer(Int64(imgData.count))])
    hdb.close()
    let xml = "wxid_sender:\n<?xml version=\"1.0\"?>\n<msg><img md5=\"\(md5)\" length=\"8\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    try fixture.insertMessage(username: group, localID: 1, rawType: 3, sortSeq: 1000, content: xml)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: group)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath))) == imgData)
}

@Test func syncImageFallbackUsesXMLengthOverStaleSizeAndThumbnailFallback() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let md5 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    let xml = "<msg><img md5=\"\(md5)\" length=\"16\" cdnthumblength=\"8\"/></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: 1000, content: xml)
    _ = try fixture.sync() // 无本地文件 -> missing

    let fakeCli = try makeFakeWxCli(in: fixture.root)
    let convHash = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-01/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    // 文件名与 md5 无关，大小 = XML length + 31
    try Data(repeating: 0x41, count: 47).write(to: imgDir.appendingPathComponent("unrelated.dat"))
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    // 模拟旧版本错误写入的 JSON size（裸 HEVC 大小）
    try store.db.execute("UPDATE attachment SET size = 10 WHERE message_id = ?", [.integer(msgID)])
    store.db.close()

    let report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsRecovered >= 1)
    let reopened = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { reopened.db.close() }
    let att = try #require(try reopened.attachments(messageID: msgID).first)
    #expect(att.status == "present")

    // 缩略图回退：无完整图，只有 size = cdnthumblength + 31 的 *_t.dat
    let friend2 = "wxid_friend2"
    try fixture.addContact(username: friend2, nick: "好友2")
    try fixture.addSession(username: friend2, lastTS: 2000, sortTS: 2000)
    let md5b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    let xmlb = "<msg><img md5=\"\(md5b)\" length=\"0\" cdnthumblength=\"8\"/></msg>"
    try fixture.insertMessage(username: friend2, localID: 1, rawType: 3, sortSeq: 2000, content: xmlb)
    let convHash2 = Insecure.MD5.hash(data: Data(friend2.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir2 = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash2)/2026-02/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir2, withIntermediateDirectories: true)
    try Data(repeating: 0x42, count: 39).write(to: imgDir2.appendingPathComponent("weird_t.dat"))
    _ = try fixture.sync(wxCli: fakeCli)
    let reopened2 = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { reopened2.db.close() }
    let convID2 = try #require(try reopened2.conversation(username: friend2)?.id)
    let msgID2 = try #require(try reopened2.allMessages(conversationID: convID2).first?.id)
    let att2 = try #require(try reopened2.attachments(messageID: msgID2).first)
    #expect(att2.status == "thumb")
    #expect(att2.storedRelPath != nil)
}

@Test func syncImageFallbackMatchesHevcMidSizeFullDat() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let md5 = "cccccccccccccccccccccccccccccccc"
    // 微信 HEVC 中间质量图片：length（原图）远大于本地 .dat 实际明文大小 hevc_mid_size
    let xml = "<msg><img md5=\"\(md5)\" length=\"500\" hevc_mid_size=\"60\" cdnthumblength=\"8\"/></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: 1000, content: xml)
    let fakeCli = try makeFakeWxCli(in: fixture.root)
    let convHash = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-12/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    // 完整图 .dat 大小 = hevc_mid_size + 31；同名缩略图 _t.dat 也存在
    try Data(repeating: 0x43, count: 60 + 31).write(to: imgDir.appendingPathComponent("randomname.dat"))
    try Data(repeating: 0x44, count: 8 + 31).write(to: imgDir.appendingPathComponent("randomname_t.dat"))

    let report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.sourceRelPath.hasSuffix("randomname.dat"))
    #expect(att.size > 0)
}

@Test func syncReparsesOutdatedParserMessages() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let group = "12345@chatroom"
    try fixture.addContact(username: group, nick: "测试群", localType: 2)
    try fixture.addSession(username: group, type: 2, lastTS: 1000, sortTS: 1000)
    let md5 = "7076dc0d589ceb4346fb82170802421c"
    let convHash = Insecure.MD5.hash(data: Data(group.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-10/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    let imgData = Data([0xFF, 0xD8, 0xFF, 0xE0, 5, 6, 7, 8])
    try imgData.write(to: imgDir.appendingPathComponent("photo.jpg"))
    let hardlinkURL = fixture.dbRoot.appendingPathComponent("hardlink/hardlink.db")
    try FileManager.default.createDirectory(at: hardlinkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let hdb = try SQLiteDatabase(path: hardlinkURL)
    try hdb.executeScript("""
    CREATE TABLE image_hardlink_info_v4(md5_hash INTEGER, md5 TEXT, type INTEGER, file_name TEXT, file_size INTEGER, modify_time INTEGER, dir1 INTEGER, dir2 INTEGER, _rowid_ INTEGER PRIMARY KEY ASC, extra_buffer BLOB);
    CREATE TABLE dir2id(username TEXT PRIMARY KEY);
    """)
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (1, ?)", [.text(convHash)])
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (2, '2026-10')")
    try hdb.execute("INSERT INTO image_hardlink_info_v4(md5, type, file_name, file_size, dir1, dir2) VALUES (?, 2, 'photo.jpg', ?, 2, 1)", [.text(md5), .integer(Int64(imgData.count))])
    hdb.close()
    let xml = "wxid_sender:\n<?xml version=\"1.0\"?>\n<msg><img md5=\"\(md5)\" length=\"8\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    try fixture.insertMessage(username: group, localID: 1, rawType: 3, sortSeq: 1000, content: xml)

    _ = try fixture.sync()
    // 模拟旧解析器结果：消息版本为 1、附件丢失 md5 且状态缺失
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    try store.db.execute("UPDATE message SET parser_version = 1")
    try store.db.execute("UPDATE attachment SET status='missing', extra_json='{\"aeskey\":\"\",\"attrs\":{},\"md5\":\"\"}', sha256=NULL, stored_rel_path=NULL")
    store.db.close()

    let report = try fixture.sync()
    #expect(report.messagesReparsed == 1)
    let reopened = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { reopened.db.close() }
    let convID = try #require(try reopened.conversation(username: group)?.id)
    let msgID = try #require(try reopened.allMessages(conversationID: convID).first?.id)
    let att = try #require(try reopened.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(try Data(contentsOf: reopened.media.url(for: try #require(att.storedRelPath))) == imgData)
    #expect(try reopened.db.queryOne("SELECT parser_version FROM message WHERE id = ?", [.integer(msgID)])?.int64(0) == Int64(ParserVersion.current))
}

@Test func attachmentRetryBackoffAndForceRetry() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let md5 = "cccccccccccccccccccccccccccccccc"
    let xml = "<msg><img md5=\"\(md5)\" length=\"16\" cdnthumblength=\"8\"/></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: 1000, content: xml)
    _ = try fixture.sync() // 缺失，retry 尝试失败记录 attempts=1
    _ = try fixture.sync()
    _ = try fixture.sync()
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let attID = try #require(try store.attachments(messageID: msgID).first?.id)
    #expect(try store.backoffAttachmentIDs(minAttempts: 3).contains(attID))
    store.db.close()

    // 文件出现，但在退避窗口内普通同步不重试
    let fakeCli = try makeFakeWxCli(in: fixture.root)
    let convHash = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-03/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    try Data(repeating: 0x43, count: 47).write(to: imgDir.appendingPathComponent("full.dat"))
    let normal = try fixture.sync(wxCli: fakeCli)
    #expect(normal.attachmentsRecovered == 0)
    let forced = try fixture.sync(options: SyncOptions(includeOfficialAccounts: false, rescanOverlapSeconds: 0, resolveMedia: true, forceAttachmentRetry: true), wxCli: fakeCli)
    #expect(forced.attachmentsRecovered >= 1)
    let reopened = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { reopened.db.close() }
    #expect(try reopened.attachments(messageID: msgID).first?.status == "present")
}

@Test func syncResolvesVideoBySizeFallbackAndThumb() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let videoDir = fixture.accountDir.appendingPathComponent("msg/video/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    let videoData = Data(repeating: 0x46, count: 47)
    try videoData.write(to: videoDir.appendingPathComponent("91c92b0846a686401bb7dc4f9be8f09a.mp4"))
    let thumbData = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 9, 9])
    try thumbData.write(to: videoDir.appendingPathComponent("91c92b0846a686401bb7dc4f9be8f09a.jpg"))
    let xml = "<videomsg length=\"47\" playlength=\"5\" md5=\"4eca167f535e6a15477fe3fa6f372537\" cdnthumblength=\"7\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: 1000, content: xml)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 2) // 视频 + 缩略图
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let atts = try store.attachments(messageID: msgID)
    let video = try #require(atts.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(video.storedRelPath))) == videoData)
    let thumb = try #require(atts.first(where: { $0.role == "thumb" && $0.kind == "image" }))
    #expect(thumb.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(thumb.storedRelPath))) == thumbData)
}

@Test func syncVoiceFallbackLooksUpVoiceInfoWhenServerIDMismatch() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 5000, sortTS: 5000)
    // VoiceInfo 中真实 svr_id=123456，local_id/create_time 与消息一致
    let mediaDB = try SQLiteDatabase(path: fixture.dbRoot.appendingPathComponent("message/media_0.db"))
    try mediaDB.executeScript("CREATE TABLE VoiceInfo(chat_name_id INTEGER, create_time INTEGER, local_id INTEGER, svr_id INTEGER, voice_data BLOB, data_index TEXT DEFAULT '0');")
    try mediaDB.execute("INSERT INTO VoiceInfo(chat_name_id, create_time, local_id, svr_id, voice_data) VALUES (1, 5000, 7, 123456, ?)", [.blob(Data("SILK".utf8))])
    mediaDB.close()
    let voiceXML = #"<msg><voicemsg voicelength="1500" length="100"/></msg>"#
    try fixture.insertMessage(username: friend, localID: 7, serverID: 999, rawType: 34, sortSeq: 5000, createTime: 5000, content: voiceXML)

    // fake wx-cli：仅当 svr_id 参数为 123456 时成功写出音频
    let script = fixture.root.appendingPathComponent("fake-voice-wxcli.sh")
    let body = """
    #!/bin/sh
    svr=""; out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) shift; out="$1" ;;
        --media-dir) shift ;;
        *) svr="$1" ;;
      esac
      shift
    done
    [ "$svr" = "123456" ] || exit 1
    printf 'ID3FAKEAUDIO' > "$out"
    exit 0
    """
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let fakeCli = WxCliTool(executable: script)!

    let report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.kind == "voice")
    #expect(att.sourceRelPath == "voice:123456")
    #expect(try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath))) == Data("ID3FAKEAUDIO".utf8))
}

@Test func syncResolvesPartialVideoViaThumbnailSizeFallback() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let videoDir = fixture.accountDir.appendingPathComponent("msg/video/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    // 部分下载的视频（大小远小于 XML length=200），文件名与消息 md5 不一致
    let partialVideo = Data(repeating: 0x50, count: 100)
    try partialVideo.write(to: videoDir.appendingPathComponent("1301ab5ecbbf81d8c44eae251d944af2.mp4"))
    let thumb = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5, 6, 7]) // 11 字节
    try thumb.write(to: videoDir.appendingPathComponent("1301ab5ecbbf81d8c44eae251d944af2_thumb.jpg"))
    let xml = "<videomsg length=\"200\" playlength=\"16\" cdnthumblength=\"11\" md5=\"645107f7cff90bf83610b97f257e96dc\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: 1000, content: xml)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 2)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let atts = try store.attachments(messageID: msgID)
    let video = try #require(atts.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    #expect(video.size == 100)
    #expect(try Data(contentsOf: store.media.url(for: try #require(video.storedRelPath))) == partialVideo)
    let thumbAtt = try #require(atts.first(where: { $0.role == "thumb" && $0.kind == "image" }))
    #expect(thumbAtt.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(thumbAtt.storedRelPath))) == thumb)
}

@Test func syncSkipsDuplicateAfterLocalIDsResetByRemigration() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    try fixture.insertMessage(username: friend, localID: 1, serverID: 777, rawType: 1, sortSeq: 1000, content: "hello")
    var report = try fixture.sync()
    #expect(report.messagesInserted == 1)

    // 模拟微信删除聊天记录后重新迁移：同一条消息 server_id 不变，但 local_id 变成新的 5
    try fixture.deleteMessage(username: friend, localID: 1)
    try fixture.insertMessage(username: friend, localID: 5, serverID: 777, rawType: 1, sortSeq: 1000, content: "hello")
    report = try fixture.sync()
    #expect(report.messagesInserted == 0)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    #expect(try store.totalMessageCount() == 1)

    // 同时清理已经存在的重复数据（模拟老版本遗留）
    try fixture.insertMessage(username: friend, localID: 6, serverID: 777, rawType: 1, sortSeq: 1000, content: "hello")
    // 直接插入会因 server_id 被判重复而跳过；通过 deduplicate 接口验证已有重复可被清理
    let convID = try #require(try store.conversation(username: friend)?.id)
    let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_dup", localID: 99, serverID: "777", sortSeq: 1000, createTime: 1000, rawType: 1, contentHash: "dup")
    let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "text", typeBase: 1, senderUsername: friend, direction: "incoming", payloadJSON: "{}", searchText: "hello"))
    #expect(try store.totalMessageCount() == 2)
    #expect(try store.deduplicateMessages(conversationID: convID) == 1)
    #expect(try store.totalMessageCount() == 1)
}


@Test func syncProgressOverallFractionCalculations() {
    let mid = SyncProgress(phase: "sync", message: "", conversationIndex: 2, conversationTotal: 4, phaseFraction: 0.5)
    let fraction = mid.overallProgress ?? -1
    #expect(abs(fraction - 0.375) < 0.0001)
    let start = SyncProgress(phase: "sync", message: "", conversationIndex: 1, conversationTotal: 4, phaseFraction: 0)
    #expect(start.overallProgress == 0)
    let done = SyncProgress(phase: "done", message: "", conversationIndex: 4, conversationTotal: 4, phaseFraction: 1)
    #expect(done.overallProgress == 1)
    let reparse = SyncProgress(phase: "reparse", message: "", itemIndex: 5, itemTotal: 10)
    #expect(reparse.overallProgress == 0.5)
    let retry = SyncProgress(phase: "retry", message: "", itemIndex: 20, itemTotal: 40)
    #expect(retry.overallProgress == 0.5)
    #expect(SyncProgress(phase: "prepare", message: "").overallProgress == nil)
}


private func syncTestTimestamp(year: Int, month: Int, day: Int) -> Int64 {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return Int64(cal.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!.timeIntervalSince1970)
}

@Test func imageMatchingPrefersSiblingThumbAndRejectsAmbiguousSameSize() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let fakeCli = try makeFakeWxCli(in: fixture.root)
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 2000, sortTS: 2000)
    let convHash = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-12/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)

    // 两个完整 .dat 大小完全相同；只有 zzz_right.dat 有匹配的缩略图兄弟文件（大小 = cdnthumblength + 31）
    let md5 = "dddddddddddddddddddddddddddddddd"
    let xml = "<msg><img md5=\"\(md5)\" length=\"500\" hevc_mid_size=\"60\" cdnthumblength=\"8\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 15)
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: ts * 1000, createTime: ts, content: xml)
    try Data(repeating: 0x41, count: 60 + 31).write(to: imgDir.appendingPathComponent("aaa_wrong.dat"))
    try Data(repeating: 0x41, count: 8 + 31).write(to: imgDir.appendingPathComponent("aaa_wrong_t.dat"))
    try Data(repeating: 0x42, count: 60 + 31).write(to: imgDir.appendingPathComponent("zzz_right.dat"))
    try Data(repeating: 0x42, count: 8 + 31).write(to: imgDir.appendingPathComponent("zzz_right_t.dat"))
    // 让 wrong 的缩略图大小不匹配，确保区分依据是兄弟缩略图
    try Data(repeating: 0x41, count: 99).write(to: imgDir.appendingPathComponent("aaa_wrong_t.dat"))

    var report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.sourceRelPath.hasSuffix("zzz_right.dat"))
    store.db.close()

    // 无法区分的同大小候选：不应猜错，保持 missing
    let fixture2 = try SyncFixture()
    defer { fixture2.cleanup() }
    let fakeCli2 = try makeFakeWxCli(in: fixture2.root)
    try fixture2.addContact(username: friend, nick: "好友")
    try fixture2.addSession(username: friend, lastTS: 3000, sortTS: 3000)
    let convHash2 = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir2 = fixture2.accountDir.appendingPathComponent("msg/attach/\(convHash2)/2026-12/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir2, withIntermediateDirectories: true)
    let md5b = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    let xmlb = "<msg><img md5=\"\(md5b)\" length=\"500\" hevc_mid_size=\"60\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    try fixture2.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: ts * 1000, createTime: ts, content: xmlb)
    try Data(repeating: 0x43, count: 60 + 31).write(to: imgDir2.appendingPathComponent("ambiguous_a.dat"))
    try Data(repeating: 0x44, count: 60 + 31).write(to: imgDir2.appendingPathComponent("ambiguous_b.dat"))
    _ = try fixture2.sync(wxCli: fakeCli2)
    let store2 = try ArchiveStore(accountID: fixture2.accountID, accountDirectory: fixture2.archiveDir)
    defer { store2.db.close() }
    let convID2 = try #require(try store2.conversation(username: friend)?.id)
    let msgID2 = try #require(try store2.allMessages(conversationID: convID2).first?.id)
    let att2 = try #require(try store2.attachments(messageID: msgID2).first)
    #expect(att2.status == "missing")
}

@Test func videoMatchingPrefersExpectedMonth() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 3000, sortTS: 3000)
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 15)
    let wrongDir = fixture.accountDir.appendingPathComponent("msg/video/2026-11", isDirectory: true)
    let rightDir = fixture.accountDir.appendingPathComponent("msg/video/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: wrongDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: rightDir, withIntermediateDirectories: true)
    let wrongData = Data(repeating: 0x31, count: 47)
    let rightData = Data(repeating: 0x32, count: 47)
    try wrongData.write(to: wrongDir.appendingPathComponent("aaa_wrong.mp4"))
    try rightData.write(to: rightDir.appendingPathComponent("zzz_right.mp4"))
    let xml = "<videomsg length=\"47\" playlength=\"5\" md5=\"ffffffffffffffffffffffffffffffff\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: ts * 1000, createTime: ts, content: xml)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.sourceRelPath.contains("/2026-12/"))
    #expect(try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath))) == rightData)
}

@Test func fileMatchingPrefersExpectedMonthAndAvoidsAmbiguousSameSize() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 4000, sortTS: 4000)
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 15)
    let wrongDir = fixture.accountDir.appendingPathComponent("msg/file/2026-11", isDirectory: true)
    let rightDir = fixture.accountDir.appendingPathComponent("msg/file/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: wrongDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: rightDir, withIntermediateDirectories: true)
    let wrongData = Data("wrong-content-16".utf8)
    let rightData = Data("right-content-16".utf8)
    #expect(wrongData.count == 16 && rightData.count == 16)
    try wrongData.write(to: wrongDir.appendingPathComponent("report.txt"))
    try rightData.write(to: rightDir.appendingPathComponent("report.txt"))
    let xml = "<msg><appmsg><title>report.txt</title><type>6</type><appattach><totallen>16</totallen><attachid>@cdn_x</attachid><fileext>txt</fileext></appattach><md5>samefilemd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: (6 << 32) | 49, sortSeq: ts * 1000, createTime: ts, content: xml)

    // 同大小但完全无关的文件：不应猜测（宁可缺失）
    let ambiguousData = Data("ambiguous-16byte".utf8)
    let otherA = Data("other-file-16byt".utf8)
    #expect(ambiguousData.count == 16 && otherA.count == 16)
    try otherA.write(to: rightDir.appendingPathComponent("other-a.bin"))
    try ambiguousData.write(to: rightDir.appendingPathComponent("other-b.bin"))
    let xmlAmbiguous = "<msg><appmsg><title>notfound.bin</title><type>6</type><appattach><totallen>16</totallen><attachid>@cdn_y</attachid><fileext>bin</fileext></appattach><md5>nofilemd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 2, rawType: (6 << 32) | 49, sortSeq: ts * 1000 + 1, createTime: ts + 1, content: xmlAmbiguous)

    let report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    #expect(report.attachmentsMissing == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgs = try store.allMessages(conversationID: convID)
    let msg1 = try #require(msgs.first(where: { $0.localId == 1 }))
    let att1 = try #require(msg1.attachments.first)
    #expect(att1.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(att1.storedRelPath))) == rightData)
    let msg2 = try #require(msgs.first(where: { $0.localId == 2 }))
    #expect(msg2.attachments.first?.status == "missing")
}


@Test func imageCorruptFullFallsBackToThumbAndRepairsCorruptPresent() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 5000, sortTS: 5000)
    let md5 = "abababababababababababababababab"
    let xml = "<msg><img md5=\"\(md5)\" length=\"60\" hevc_mid_size=\"60\" cdnthumblength=\"8\" cdnthumbwidth=\"10\" cdnthumbheight=\"20\"/></msg>"
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 16)
    try fixture.insertMessage(username: friend, localID: 1, rawType: 3, sortSeq: ts * 1000, createTime: ts, content: xml)
    let convHash = Insecure.MD5.hash(data: Data(friend.utf8)).map { String(format: "%02x", $0) }.joined()
    let imgDir = fixture.accountDir.appendingPathComponent("msg/attach/\(convHash)/2026-12/Img", isDirectory: true)
    try FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
    try Data(repeating: 0x41, count: 60 + 31).write(to: imgDir.appendingPathComponent("badfull.dat"))
    try Data(repeating: 0x42, count: 8 + 31).write(to: imgDir.appendingPathComponent("badfull_t.dat"))

    // fake wx-cli：完整 .dat 输出损坏的大 JPEG（>1KB），缩略图输出小 JPEG
    let script = fixture.root.appendingPathComponent("fake-corrupt-wxcli.sh")
    let body = """
    #!/bin/sh
    inp=""; out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) shift; out="$1" ;;
        *.dat) inp="$1" ;;
      esac
      shift
    done
    case "$inp" in
      *_t.dat)
        printf '\\377\\330\\377\\340FAKETHUMB' > "$out"
        ;;
      *)
        printf '\\377\\330\\377\\330' > "$out"
        dd if=/dev/zero bs=2048 count=1 >> "$out" 2>/dev/null
        ;;
    esac
    exit 0
    """
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let fakeCli = WxCliTool(executable: script)!

    _ = try fixture.sync(wxCli: fakeCli)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "thumb")

    // 模拟历史上被错误写成 present 的损坏图片
    let corrupt = Data([0xFF, 0xD8, 0xFF, 0xD8] + [UInt8](repeating: 0, count: 2048))
    let corruptStored = try store.media.storeData(corrupt, ext: "jpg")
    try store.db.execute(
        "UPDATE attachment SET status='present', sha256=?, stored_rel_path=?, size=?, mime='image/jpeg' WHERE id=?",
        [.text(corruptStored.sha256), .text(corruptStored.relativePath), .integer(corruptStored.size), .integer(att.id ?? 0)]
    )
    store.db.close()

    _ = try fixture.sync(wxCli: fakeCli)
    let reopened = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { reopened.db.close() }
    att = try #require(try reopened.attachments(messageID: msgID).first)
    #expect(att.status == "thumb")
    let thumbData = try Data(contentsOf: reopened.media.url(for: try #require(att.storedRelPath)))
    #expect(thumbData.starts(with: [0xFF, 0xD8, 0xFF, 0xE0]))
}

@Test func videoMatchingDoesNotGuessAmbiguousSameSize() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 5000, sortTS: 5000)
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 16)
    let dir = fixture.accountDir.appendingPathComponent("msg/video/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data(repeating: 0x61, count: 47).write(to: dir.appendingPathComponent("a.mp4"))
    try Data(repeating: 0x62, count: 47).write(to: dir.appendingPathComponent("b.mp4"))
    let xml = "<videomsg length=\"47\" playlength=\"5\" md5=\"1234567890abcdef1234567890abcdef\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: ts * 1000, createTime: ts, content: xml)
    let report = try fixture.sync()
    #expect(report.attachmentsMissing == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "missing")
}

@Test func videoMatchingUsesHardlinkTable() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 5000, sortTS: 5000)
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 16)
    let dir = fixture.accountDir.appendingPathComponent("msg/video/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let videoData = Data(repeating: 0x63, count: 47)
    try videoData.write(to: dir.appendingPathComponent("randomname.mp4"))
    let md5 = "fedcba0987654321fedcba0987654321"
    let hdbURL = fixture.dbRoot.appendingPathComponent("hardlink/hardlink.db")
    try FileManager.default.createDirectory(at: hdbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let hdb = try SQLiteDatabase(path: hdbURL)
    try hdb.executeScript("""
    CREATE TABLE video_hardlink_info_v4(md5_hash INTEGER, md5 TEXT, type INTEGER, file_name TEXT, file_size INTEGER, modify_time INTEGER, dir1 INTEGER, dir2 INTEGER, _rowid_ INTEGER PRIMARY KEY ASC, extra_buffer BLOB);
    CREATE TABLE dir2id(username TEXT PRIMARY KEY);
    """)
    try hdb.execute("INSERT INTO dir2id(rowid, username) VALUES (1, '2026-12')")
    try hdb.execute("INSERT INTO video_hardlink_info_v4(md5, type, file_name, file_size, dir1, dir2) VALUES (?, 2, 'randomname.mp4', ?, 1, 1)", [.text(md5), .integer(Int64(videoData.count))])
    hdb.close()
    let xml = "<videomsg length=\"999\" playlength=\"5\" md5=\"\(md5)\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: ts * 1000, createTime: ts, content: xml)
    let report = try fixture.sync()
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(att.storedRelPath))) == videoData)
}

@Test func voiceZeroByteOutputIsTreatedAsMissing() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 6000, sortTS: 6000)
    let mediaDB = try SQLiteDatabase(path: fixture.dbRoot.appendingPathComponent("message/media_0.db"))
    try mediaDB.executeScript("CREATE TABLE VoiceInfo(chat_name_id INTEGER, create_time INTEGER, local_id INTEGER, svr_id INTEGER, voice_data BLOB, data_index TEXT DEFAULT '0');")
    try mediaDB.execute("INSERT INTO VoiceInfo(chat_name_id, create_time, local_id, svr_id, voice_data) VALUES (1, 6000, 1, 999, ?)", [.blob(Data("SILK".utf8))])
    mediaDB.close()
    try fixture.insertMessage(username: friend, localID: 1, serverID: 999, rawType: 34, sortSeq: 6000, createTime: 6000, content: #"<msg><voicemsg voicelength="100"/></msg>"#)
    let script = fixture.root.appendingPathComponent("fake-empty-voice.sh")
    let body = """
    #!/bin/sh
    out=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then shift; out="$1"; fi
      shift
    done
    : > "$out"
    exit 0
    """
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let fakeCli = WxCliTool(executable: script)!
    let report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsStored == 0)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    #expect(try store.attachments(messageID: msgID).first?.status == "missing")
}


@Test func stickerMatchingRejectsEncryptedDatFile() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 7000, sortTS: 7000)
    let md5 = "cafebabecafebabecafebabecafebabe"
    let ts = syncTestTimestamp(year: 2026, month: 12, day: 17)
    try fixture.insertMessage(username: friend, localID: 1, rawType: 47, sortSeq: ts * 1000, createTime: ts, content: #"<msg><emoji md5="\#(md5)" len="64"/></msg>"#)
    let attachDir = fixture.accountDir.appendingPathComponent("msg/attach/random/2026-12/Sticker", isDirectory: true)
    try FileManager.default.createDirectory(at: attachDir, withIntermediateDirectories: true)
    // 同 md5 的 .dat 是加密媒体文件，不是表情图片
    try Data(repeating: 0x7A, count: 64).write(to: attachDir.appendingPathComponent("\(md5).dat"))
    let report = try fixture.sync()
    #expect(report.attachmentsStored == 0)
    #expect(report.attachmentsMissing == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    #expect(try store.attachments(messageID: msgID).first?.status == "missing")
}

// MARK: - 回归测试：附件重试/恢复修复

@Test func videoPresentPreservedWhenSourceRemovedAndNotDowngraded() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let videoDir = fixture.accountDir.appendingPathComponent("msg/video/2026-12", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    let partial = Data(repeating: 0x50, count: 100)
    let mp4 = videoDir.appendingPathComponent("partial.mp4")
    try partial.write(to: mp4)
    let thumb = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4])
    try thumb.write(to: videoDir.appendingPathComponent("partial.jpg"))
    let xml = "<videomsg length=\"200\" playlength=\"16\" cdnthumblength=\"8\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: 1000, createTime: 1000, content: xml)

    _ = try fixture.sync()
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var atts = try store.attachments(messageID: msgID)
    var video = try #require(atts.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    #expect(video.size == 100)

    // 微信清理了本地源视频；已归档的视频仍应保持 present，不能被重试降级成 missing
    try FileManager.default.removeItem(at: mp4)
    let report = try fixture.sync()
    #expect(report.attachmentsRecovered == 0)
    atts = try store.attachments(messageID: msgID)
    video = try #require(atts.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    #expect(video.size == 100)
    #expect(try Data(contentsOf: store.media.url(for: try #require(video.storedRelPath))) == partial)
}

@Test func retryMissingVideoRestoresAndAddsThumbnailExtra() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let xml = "<videomsg length=\"47\" playlength=\"5\" md5=\"11112222333344445555666677778888\" cdnthumblength=\"7\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: 1000, createTime: 1000, content: xml)
    var report = try fixture.sync()
    #expect(report.attachmentsMissing == 1)

    let videoDir = fixture.accountDir.appendingPathComponent("msg/video/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    let videoData = Data(repeating: 0x46, count: 47)
    try videoData.write(to: videoDir.appendingPathComponent("clip.mp4"))
    let thumbData = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 9, 9])
    try thumbData.write(to: videoDir.appendingPathComponent("clip.jpg"))

    report = try fixture.sync()
    #expect(report.attachmentsRecovered == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let atts = try store.attachments(messageID: msgID)
    let video = try #require(atts.first(where: { $0.kind == "video" }))
    #expect(video.status == "present")
    let thumb = try #require(atts.first(where: { $0.role == "thumb" && $0.kind == "image" }))
    #expect(thumb.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(thumb.storedRelPath))) == thumbData)
}

@Test func videoThumbnailRepairedWhenStoredFileLost() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let videoDir = fixture.accountDir.appendingPathComponent("msg/video/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    let videoData = Data(repeating: 0x46, count: 47)
    try videoData.write(to: videoDir.appendingPathComponent("clip.mp4"))
    let thumbData = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 9, 9])
    try thumbData.write(to: videoDir.appendingPathComponent("clip.jpg"))
    let xml = "<videomsg length=\"47\" playlength=\"5\" md5=\"11112222333344445555666677778888\" cdnthumblength=\"7\"/>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: 43, sortSeq: 1000, createTime: 1000, content: xml)

    _ = try fixture.sync()
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    var thumb = try #require(try store.attachments(messageID: msgID).first(where: { $0.role == "thumb" && $0.kind == "image" }))
    #expect(thumb.status == "present")
    let thumbURL = store.media.url(for: try #require(thumb.storedRelPath))
    #expect(FileManager.default.fileExists(atPath: thumbURL.path))
    try FileManager.default.removeItem(at: thumbURL)

    let report = try fixture.sync()
    #expect(report.attachmentsRecovered >= 1)
    thumb = try #require(try store.attachments(messageID: msgID).first(where: { $0.role == "thumb" && $0.kind == "image" }))
    #expect(thumb.status == "present")
    #expect(try Data(contentsOf: store.media.url(for: try #require(thumb.storedRelPath))) == thumbData)
}

@Test func fileMatchingRejectsSameNameDifferentSize() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addSession(username: friend, lastTS: 1000, sortTS: 1000)
    let fileDir = fixture.accountDir.appendingPathComponent("msg/file/2026-01", isDirectory: true)
    try FileManager.default.createDirectory(at: fileDir, withIntermediateDirectories: true)
    // 同名但大小不同的旧文件：不能仅凭文件名匹配
    try Data("old".utf8).write(to: fileDir.appendingPathComponent("report.txt"))
    let xml = "<msg><appmsg><title>report.txt</title><type>6</type><appattach><totallen>16</totallen><attachid>@cdn_x</attachid><fileext>txt</fileext></appattach><md5>nomatchmd5</md5></appmsg></msg>"
    try fixture.insertMessage(username: friend, localID: 1, rawType: (6 << 32) | 49, sortSeq: 1000, content: xml)
    let report = try fixture.sync()
    #expect(report.attachmentsStored == 0)
    #expect(report.attachmentsMissing == 1)
}

@Test func voiceFallbackFiltersByChatNameID() throws {
    let fixture = try SyncFixture()
    defer { fixture.cleanup() }
    let friend = "wxid_friend"
    let other = "wxid_other"
    try fixture.addContact(username: friend, nick: "好友")
    try fixture.addContact(username: other, nick: "另一人")
    try fixture.addSession(username: friend, lastTS: 5000, sortTS: 5000)
    let mediaDB = try SQLiteDatabase(path: fixture.dbRoot.appendingPathComponent("message/media_0.db"))
    try mediaDB.executeScript("""
    CREATE TABLE Name2Id(user_name TEXT PRIMARY KEY);
    CREATE TABLE VoiceInfo(chat_name_id INTEGER, create_time INTEGER, local_id INTEGER, svr_id INTEGER, voice_data BLOB, data_index TEXT DEFAULT '0');
    """)
    try mediaDB.execute("INSERT INTO Name2Id(rowid, user_name) VALUES (1, ?)", [.text(friend)])
    try mediaDB.execute("INSERT INTO Name2Id(rowid, user_name) VALUES (2, ?)", [.text(other)])
    // 两个会话同一秒、同一 local_id：旧实现 LIMIT 1 可能取到 other 的 svr_id
    try mediaDB.execute("INSERT INTO VoiceInfo(chat_name_id, create_time, local_id, svr_id, voice_data) VALUES (2, 5000, 7, 222222, ?)", [.blob(Data("SILK".utf8))])
    try mediaDB.execute("INSERT INTO VoiceInfo(chat_name_id, create_time, local_id, svr_id, voice_data) VALUES (1, 5000, 7, 111111, ?)", [.blob(Data("SILK".utf8))])
    mediaDB.close()

    let voiceXML = #"<msg><voicemsg voicelength="1500" length="100"/></msg>"#
    try fixture.insertMessage(username: friend, localID: 7, serverID: 999, rawType: 34, sortSeq: 5000, createTime: 5000, content: voiceXML)
    let script = fixture.root.appendingPathComponent("fake-voice-chat-filter.sh")
    let body = """
    #!/bin/sh
    svr=""; out=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) shift; out="$1" ;;
        --media-dir) shift ;;
        *) svr="$1" ;;
      esac
      shift
    done
    [ "$svr" = "111111" ] || exit 1
    printf 'ID3FAKEAUDIO' > "$out"
    exit 0
    """
    try body.write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let fakeCli = WxCliTool(executable: script)!

    let report = try fixture.sync(wxCli: fakeCli)
    #expect(report.attachmentsStored == 1)
    let store = try ArchiveStore(accountID: fixture.accountID, accountDirectory: fixture.archiveDir)
    defer { store.db.close() }
    let convID = try #require(try store.conversation(username: friend)?.id)
    let msgID = try #require(try store.allMessages(conversationID: convID).first?.id)
    let att = try #require(try store.attachments(messageID: msgID).first)
    #expect(att.status == "present")
    #expect(att.sourceRelPath == "voice:111111")
}

@Test func imageMimeSniffDoesNotTreatMP4FtypAsHEIC() {
    var mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8)
    mp4.append(contentsOf: [0, 0, 0, 0])
    #expect(MediaResolver.sniffImageMime(data: mp4) == nil)
    var heic = Data([0, 0, 0, 0x18]) + Data("ftypheic".utf8)
    heic.append(contentsOf: [0, 0, 0, 0])
    #expect(MediaResolver.sniffImageMime(data: heic) == "image/heic")
}

@Test func postProcessorDoesNotStarveLaterImagesWhenFirstHasNoText() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fig-ocr-starvation-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    // 1x1 白色 PNG，无文字
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAFgwJ/lK3T7wAAAABJRU5ErkJggg=="
    let png = try #require(Data(base64Encoded: pngBase64))
    let store = try ArchiveStore(accountID: "acct", accountDirectory: dir.appendingPathComponent("acct"))
    defer { store.db.close() }
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友")
    for i in 1...2 {
        let stored = try store.media.storeData(png, ext: "png")
        let att = Attachment(role: "main", kind: "image", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, mime: "image/png", status: "present")
        let raw = RawSourceMessage(sourceDB: "message_0.db", sourceTable: "Msg_x", localID: Int64(i), serverID: String(i), sortSeq: Int64(i * 1000), createTime: Int64(i), rawType: 3, contentHash: "h\(i)")
        let (sid, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
        _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sid, raw: raw, decoded: DecodedMessage(category: "image", typeBase: 3, senderUsername: "wxid_friend", direction: "incoming", payloadJSON: "{}", searchText: "", attachments: [att]))
    }
    _ = PostProcessor.run(store: store, voiceEnabled: false, ocrEnabled: true, limit: 1)
    _ = PostProcessor.run(store: store, voiceEnabled: false, ocrEnabled: true, limit: 1)
    let attempted = try store.db.query("SELECT ocr_attempts FROM attachment ORDER BY id ASC").map { $0.int64(0) }
    #expect(attempted.count == 2)
    #expect(attempted.allSatisfy { $0 >= 1 })
}
