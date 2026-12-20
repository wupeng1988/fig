import Foundation
import Testing
typealias FigAttachment = FigCore.Attachment
@testable import FigCore
@testable import FigExport

private func tempDir(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeStore(accountDirectory: URL) throws -> ArchiveStore {
    try ArchiveStore(accountID: "acct", accountDirectory: accountDirectory)
}

private func insertMessage(
    store: ArchiveStore,
    convID: Int64,
    localID: Int64,
    category: String,
    searchText: String,
    payloadJSON: String,
    createTime: Int64,
    attachments: [FigAttachment] = [],
    sender: String = "wxid_friend",
    direction: String = "incoming",
    rawType: Int64 = 1
) throws {
    let raw = RawSourceMessage(
        sourceDB: "message_0.db", sourceTable: "Msg_test", localID: localID,
        serverID: String(localID), sortSeq: createTime * 1000, createTime: createTime,
        rawType: rawType, contentText: searchText, contentHash: "hash-\(localID)"
    )
    let (sourceID, _) = try store.upsertSourceMessage(conversationID: convID, raw: raw)
    let decoded = DecodedMessage(
        category: category, typeBase: rawType & 0xFFFF_FFFF, senderUsername: sender,
        direction: direction, payloadJSON: payloadJSON, searchText: searchText,
        attachments: attachments
    )
    _ = try store.upsertMessage(conversationID: convID, sourceMessageID: sourceID, raw: raw, decoded: decoded)
}

@Test func htmlExportSingleConversationWithInlineImageAndFile() throws {
    let dir = try tempDir("fig-export")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友 <测试>", lastTimestamp: 3000, sortTimestamp: 3000)

    let imageData = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5])
    let storedImage = try store.media.storeData(imageData, ext: "jpg")
    let imageAttachment = FigAttachment(kind: "image", sha256: storedImage.sha256, storedRelPath: storedImage.relativePath, size: storedImage.size, mime: "image/jpeg", status: "present")
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: #"{"v":1,"md5":"abc"}"#, createTime: 1000, attachments: [imageAttachment], rawType: 3)

    let fileData = Data("hello file content".utf8)
    let storedFile = try store.media.storeData(fileData, ext: "txt")
    let fileAttachment = FigAttachment(kind: "file", sha256: storedFile.sha256, storedRelPath: storedFile.relativePath, size: storedFile.size, mime: "text/plain", originalName: "report.txt", status: "present")
    try insertMessage(store: store, convID: convID, localID: 2, category: "file", searchText: "report.txt", payloadJSON: #"{"v":1,"title":"report.txt"}"#, createTime: 2000, attachments: [fileAttachment], rawType: (6 << 32) | 49)

    let text = "你好 <script>alert('x')</script> & \"quoted\"\n第二行"
    try insertMessage(store: store, convID: convID, localID: 3, category: "text", searchText: text, payloadJSON: #"{"v":1,"text":"你好 <script>alert('x')</script> & \"quoted\"\n第二行"}"#, createTime: 3000, rawType: 1)

    let linkPayload = #"{"v":1,"title":"危险链接","des":"desc","url":"javascript:alert(1)"}"#
    try insertMessage(store: store, convID: convID, localID: 4, category: "link", searchText: "危险链接 desc", payloadJSON: linkPayload, createTime: 4000, rawType: (5 << 32) | 49)

    try insertMessage(store: store, convID: convID, localID: 5, category: "text", searchText: "我发的", payloadJSON: #"{"v":1,"text":"我发的"}"#, createTime: 5000, sender: "wxid_self", direction: "outgoing", rawType: 1)

    // 头像
    let avatarData = Data([0xFF, 0xD8, 0xFF, 0xE0, 11, 22, 33])
    let storedAvatar = try store.media.storeData(avatarData, ext: "jpg")
    try store.setConversationAvatar(username: "wxid_friend", avatarSha256: storedAvatar.sha256)
    try store.ensureContactAvatar(username: "wxid_friend", avatarSha256: storedAvatar.sha256)

    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let exporter = HTMLExporter(store: store)
    let result = try exporter.export(conversations: [conv], to: outDir)
    #expect(result.totalMessages == 5)
    #expect(result.pages.count == 1)
    #expect(result.indexPath == "index.html")

    let indexHTML = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    #expect(indexHTML.contains("好友 &lt;测试&gt;"))
    #expect(indexHTML.contains(result.pages[0].relativePath))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("assets/style.css").path))

    let page = result.pages[0]
    let pageHTML = try String(contentsOf: outDir.appendingPathComponent(page.relativePath), encoding: .utf8)
    #expect(pageHTML.contains("data:image/jpeg;base64,"))
    #expect(pageHTML.contains("data:image/jpeg;base64,\(imageData.base64EncodedString())"))
    #expect(pageHTML.contains("files/report.txt"))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("files/report.txt").path))
    #expect(try Data(contentsOf: outDir.appendingPathComponent("files/report.txt")) == fileData)
    #expect(pageHTML.contains("&lt;script&gt;").self)
    #expect(!pageHTML.contains("<script>alert('x')</script>"))
    #expect(!pageHTML.contains("href=\"javascript:"))
    #expect(pageHTML.contains("危险链接"))
    #expect(pageHTML.contains("返回索引"))
    #expect(pageHTML.contains("我发的"))
    // 头像、图片放大脚本
    #expect(pageHTML.contains("avatars/\(storedAvatar.sha256).jpg"))
    #expect(pageHTML.contains("class=\"avatar\""))
    #expect(pageHTML.contains("assets/app.js"))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("avatars/\(storedAvatar.sha256).jpg").path))
    #expect(try Data(contentsOf: outDir.appendingPathComponent("avatars/\(storedAvatar.sha256).jpg")) == avatarData)
    let appJS = try String(contentsOf: outDir.appendingPathComponent("assets/app.js"), encoding: .utf8)
    #expect(appJS.contains("fig-lightbox"))
    #expect(appJS.contains("msg-image"))
    let css = try String(contentsOf: outDir.appendingPathComponent("assets/style.css"), encoding: .utf8)
    #expect(css.contains(".lightbox"))
    #expect(css.contains(".chat-window"))
    #expect(css.contains("border-left"))
    #expect(css.contains("border-right"))
    #expect(css.contains(".avatar"))
    // 所有消息 id 恰好出现一次
    for i in 1...5 {
        #expect(pageHTML.components(separatedBy: "data-mid=\"\(i)\"").count == 2)
    }
    let manifest = try String(contentsOf: outDir.appendingPathComponent("manifest.json"), encoding: .utf8)
    #expect(manifest.contains("\"total_messages\" : 5"))
}

@Test func htmlExportPaginatesAtMessageBoundaries() throws {
    let dir = try tempDir("fig-export-pages")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "分页测试", lastTimestamp: 100, sortTimestamp: 100)
    let body = String(repeating: "消息内容", count: 60)
    for i in 1...20 {
        let payload = MessageDecoderJSON.text(body + " #\(i)")
        try insertMessage(store: store, convID: convID, localID: Int64(i), category: "text", searchText: body + " #\(i)", payloadJSON: payload, createTime: Int64(i) * 1000, rawType: 1)
    }
    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let limit = 16 * 1024
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(pageSizeLimitBytes: limit)
    )
    #expect(result.pages.count > 1)
    #expect(result.totalMessages == 20)
    #expect(result.pages.map(\.messageCount).reduce(0, +) == 20)
    var seenIDs: Set<String> = []
    for page in result.pages {
        #expect(page.byteSize <= limit + 4096, "page size \(page.byteSize) exceeds limit")
        let html = try String(contentsOf: outDir.appendingPathComponent(page.relativePath), encoding: .utf8)
        #expect(html.contains("第 \(page.pageIndex) / \(result.pages.count) 页"))
        let matches = html.components(separatedBy: "data-mid=\"").dropFirst().compactMap { $0.split(separator: "\"").first.map(String.init) }
        #expect(matches.count == page.messageCount)
        for id in matches { #expect(seenIDs.insert(id).inserted) }
    }
    #expect(seenIDs.count == 20)
    // 导航链接存在
    if result.pages.count >= 2 {
        let p1 = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
        #expect(p1.contains("part-0002.html"))
        let p2 = try String(contentsOf: outDir.appendingPathComponent(result.pages[1].relativePath), encoding: .utf8)
        #expect(p2.contains("part-0001.html"))
    }
    let index = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    for page in result.pages {
        #expect(index.contains(page.relativePath))
    }
}

@Test func htmlExportOversizedMessageGetsOwnPageAndWarning() throws {
    let dir = try tempDir("fig-export-big")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "大图", lastTimestamp: 100, sortTimestamp: 100)
    let bigImage = Data(repeating: 0xAB, count: 40_000)
    let stored = try store.media.storeData(bigImage, ext: "jpg")
    let attachment = FigAttachment(kind: "image", sha256: stored.sha256, storedRelPath: stored.relativePath, size: stored.size, mime: "image/jpeg", status: "present")
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: "{}", createTime: 1000, attachments: [attachment], rawType: 3)
    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(pageSizeLimitBytes: 16 * 1024)
    )
    #expect(result.pages.count == 1)
    #expect(result.pages[0].messageCount == 1)
    #expect(!result.warnings.isEmpty)
}

@Test func htmlExportHandlesMultipleConversations() throws {
    let dir = try tempDir("fig-export-multi")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let c1 = try store.upsertConversation(username: "wxid_a", kind: "friend", displayName: "A", lastTimestamp: 2000, sortTimestamp: 2000)
    let c2 = try store.upsertConversation(username: "b@chatroom", kind: "group", displayName: "群B", lastTimestamp: 3000, sortTimestamp: 3000)
    try insertMessage(store: store, convID: c1, localID: 1, category: "text", searchText: "a1", payloadJSON: MessageDecoderJSON.text("a1"), createTime: 1000)
    try insertMessage(store: store, convID: c2, localID: 1, category: "text", searchText: "b1", payloadJSON: MessageDecoderJSON.text("b1"), createTime: 2000)
    let convs = try store.conversations()
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(conversations: convs, to: outDir)
    #expect(result.totalMessages == 2)
    #expect(result.pages.count == 2)
    let index = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    #expect(index.contains("A"))
    #expect(index.contains("群B"))
    #expect(index.contains(result.pages[0].relativePath))
    #expect(index.contains(result.pages[1].relativePath))
}

enum MessageDecoderJSON {
    static func text(_ string: String) -> String {
        let obj: [String: Any] = ["v": 1, "text": string]
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}

@Test func plainTextAndJSONExporter() throws {
    let dir = try tempDir("fig-export-text")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "好友", lastTimestamp: 1000, sortTimestamp: 1000)
    try insertMessage(store: store, convID: convID, localID: 1, category: "text", searchText: "你好文本", payloadJSON: JSONSerializationHelper.text("你好文本"), createTime: 1000, rawType: 1)
    let voice = FigAttachment(kind: "voice", sha256: "v1", storedRelPath: "media/v1.mp3", size: 10, mime: "audio/mpeg", status: "present", transcription: "语音转写内容")
    try insertMessage(store: store, convID: convID, localID: 2, category: "voice", searchText: "", payloadJSON: "{}", createTime: 2000, attachments: [voice], rawType: 34)
    let conv = try #require(try store.conversation(id: convID))
    let exporter = PlainTextExporter(store: store)
    let txtURL = try exporter.exportTXT(conversation: conv, to: dir.appendingPathComponent("out"))
    let txt = try String(contentsOf: txtURL, encoding: .utf8)
    #expect(txt.contains("你好文本"))
    #expect(txt.contains("语音转写内容"))
    #expect(txt.contains("好友 (wxid_friend)"))
    let jsonURL = try exporter.exportJSON(conversation: conv, to: dir.appendingPathComponent("out"))
    let jsonText = try String(contentsOf: jsonURL, encoding: .utf8)
    #expect(jsonText.contains("\"count\" : 2"))
    #expect(jsonText.contains("你好文本"))
    #expect(jsonText.contains("语音转写内容"))
}

enum JSONSerializationHelper {
    static func text(_ string: String) -> String {
        let obj: [String: Any] = ["v": 1, "text": string]
        let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        return String(data: data, encoding: .utf8)!
    }
}

@Test func htmlExportPaginatesByMessageCountAndIncludesEnhancedUI() throws {
    let dir = try tempDir("fig-export-count")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "分页与样式", lastTimestamp: 1000, sortTimestamp: 1000)
    let day1: Int64 = 1_765_000_000
    let day2 = day1 + 86_400
    for i in 0..<8 {
        let ts = (i < 4 ? day1 : day2) + Int64(i) * 60
        try insertMessage(
            store: store, convID: convID, localID: Int64(i + 1), category: "text",
            searchText: "消息 \(i)", payloadJSON: JSONSerializationHelper.text("消息 \(i)"),
            createTime: ts, rawType: 1
        )
    }
    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(messagesPerPage: 3)
    )
    #expect(result.pages.count == 3)
    #expect(result.pages.map(\.messageCount) == [3, 3, 2])
    #expect(result.totalMessages == 8)

    let page1 = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    let page2 = try String(contentsOf: outDir.appendingPathComponent(result.pages[1].relativePath), encoding: .utf8)
    #expect(page1.contains("class=\"date-divider\""))
    #expect(page1.contains("id=\"msg-search\""))
    #expect(page1.contains("id=\"back-to-top\""))
    #expect(page1.contains("class=\"chat-window\""))
    #expect(page1.contains("copy-btn"))
    #expect(page2.contains("class=\"date-divider\""))
    let index = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    #expect(index.contains("id=\"index-search\""))
    #expect(index.contains("page-list"))
    let js = try String(contentsOf: outDir.appendingPathComponent("assets/app.js"), encoding: .utf8)
    #expect(js.contains("applyMsgSearch"))
    #expect(js.contains("ArrowRight"))
    #expect(js.contains("applyIndexSearch"))
    #expect(js.contains("fallbackCopy"))
}
