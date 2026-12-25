import AppKit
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

@Test func htmlExportSingleConversationWithExternalImageAndFile() throws {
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
    #expect(!pageHTML.contains("data:image/jpeg;base64,"))
    #expect(pageHTML.contains("media/\(storedImage.sha256).jpg"))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("media/\(storedImage.sha256).jpg").path))
    #expect(try Data(contentsOf: outDir.appendingPathComponent("media/\(storedImage.sha256).jpg")) == imageData)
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
    #expect(appJS.contains("global-search-panel"))
    #expect(appJS.contains("runGlobalSearch"))
    #expect(pageHTML.contains("data-copy="))
    #expect(pageHTML.contains("search-manifest.js"))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("assets/search-manifest.js").path))
    #expect(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("conv/\(HTMLExporter.slug(for: conv))/search.js").path))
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
    #expect(manifest.contains("\"search_index\" : \"assets/search-manifest.js\""))
    #expect(manifest.contains("\"conversations\""))
    #expect(manifest.contains("\"first_preview\""))
}

@Test func htmlExportEmbedImagesOptionStillInlinesImages() throws {
    let dir = try tempDir("fig-export-embed")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "内嵌图片", lastTimestamp: 1000, sortTimestamp: 1000)
    let imageData = Data([0xFF, 0xD8, 0xFF, 0xE0, 9, 8, 7, 6])
    let storedImage = try store.media.storeData(imageData, ext: "jpg")
    let imageAttachment = FigAttachment(kind: "image", sha256: storedImage.sha256, storedRelPath: storedImage.relativePath, size: storedImage.size, mime: "image/jpeg", status: "present")
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: "{}", createTime: 1000, attachments: [imageAttachment], rawType: 3)
    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(embedImages: true)
    )
    let page = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    #expect(page.contains("data:image/jpeg;base64,\(imageData.base64EncodedString())"))
    #expect(!FileManager.default.fileExists(atPath: outDir.appendingPathComponent("media/\(storedImage.sha256).jpg").path))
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
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "超长消息", lastTimestamp: 100, sortTimestamp: 100)
    let hugeText = String(repeating: "超长消息内容", count: 3500)
    try insertMessage(
        store: store, convID: convID, localID: 1, category: "text",
        searchText: hugeText, payloadJSON: MessageDecoderJSON.text(hugeText),
        createTime: 1000, rawType: 1
    )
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


private func makeTestJPEG(width: Int, height: Int) -> Data {
    let image = NSImage(size: NSSize(width: width, height: height))
    image.lockFocus()
    NSColor(calibratedRed: 0.85, green: 0.25, blue: 0.35, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSColor(calibratedRed: 0.2, green: 0.6, blue: 0.8, alpha: 1).setFill()
    NSRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2).fill()
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else {
        return Data()
    }
    return jpeg
}

private func makeTimestamp(year: Int, month: Int, day: Int, hour: Int = 12) -> Int64 {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let date = cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    return Int64(date.timeIntervalSince1970)
}

@Test func htmlExportExternalMediaDedupThumbnailsAndSearchIndex() throws {
    let dir = try tempDir("fig-export-media")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "媒体去重", lastTimestamp: 3000, sortTimestamp: 3000)

    let jpeg = makeTestJPEG(width: 900, height: 700)
    #expect(!jpeg.isEmpty)
    let storedImage = try store.media.storeData(jpeg, ext: "jpg")
    let imageAttachment = FigAttachment(
        kind: "image", sha256: storedImage.sha256, storedRelPath: storedImage.relativePath,
        size: storedImage.size, mime: "image/jpeg", width: 900, height: 700, status: "present"
    )
    let dayTS = makeTimestamp(year: 2026, month: 3, day: 1)
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: "{}", createTime: dayTS, attachments: [imageAttachment], rawType: 3)
    try insertMessage(store: store, convID: convID, localID: 2, category: "text", searchText: "第一页文本\n第二行", payloadJSON: MessageDecoderJSON.text("第一页文本\n第二行"), createTime: dayTS + 1, rawType: 1)
    try insertMessage(store: store, convID: convID, localID: 3, category: "image", searchText: "", payloadJSON: "{}", createTime: dayTS + 2, attachments: [imageAttachment], rawType: 3)
    try insertMessage(store: store, convID: convID, localID: 4, category: "text", searchText: "第二页文本", payloadJSON: MessageDecoderJSON.text("第二页文本"), createTime: dayTS + 3, rawType: 1)

    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(messagesPerPage: 2, exportTitle: "测试导出")
    )
    #expect(result.pages.count == 2)
    #expect(result.pages[0].messageCount == 2)
    #expect(result.pages[1].messageCount == 2)
    #expect(result.pages[0].firstPreview.contains("图片") || result.pages[0].firstPreview.contains("[图片]"))
    #expect(result.pages[1].lastPreview == "第二页文本")

    let mediaDir = outDir.appendingPathComponent("media")
    let mediaFiles = try FileManager.default.contentsOfDirectory(atPath: mediaDir.path).sorted()
    #expect(mediaFiles.contains("\(storedImage.sha256).jpg"))
    #expect(mediaFiles.contains("\(storedImage.sha256)-thumb.jpg"))
    #expect(mediaFiles.count == 2, "same image should be deduplicated: \(mediaFiles)")

    let p1 = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    let p2 = try String(contentsOf: outDir.appendingPathComponent(result.pages[1].relativePath), encoding: .utf8)
    #expect(!p1.contains("data:image/jpeg;base64,"))
    #expect(p1.contains("-thumb.jpg"))
    #expect(p1.contains("data-full=\"../../media/\(storedImage.sha256).jpg\""))
    #expect(p2.contains("src=\"../../media/\(storedImage.sha256)-thumb.jpg\""))
    #expect(p1.contains("data-copy=\"第一页文本&#10;第二行\""))
    #expect(p1.contains("data-context=\"chat\""))
    #expect(p1.contains("data-rel=\"conv/\(HTMLExporter.slug(for: conv))/part-0001.html\""))
    #expect(p1.contains("Content-Security-Policy"))
    #expect(p2.contains("part-0001.html"))

    let index = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    #expect(index.contains("测试导出"))
    #expect(index.contains("date-jump"))
    #expect(index.contains("page-preview"))
    #expect(index.contains("第一页文本"))
    #expect(index.contains("第二页文本"))
    #expect(index.contains("search-manifest.js"))

    let searchManifest = try String(contentsOf: outDir.appendingPathComponent("assets/search-manifest.js"), encoding: .utf8)
    #expect(searchManifest.contains("FIG_SEARCH_MANIFEST"))
    #expect(searchManifest.contains("conv/\(HTMLExporter.slug(for: conv))/search.js"))
    #expect(searchManifest.contains("媒体去重"))
    let shard = try String(contentsOf: outDir.appendingPathComponent("conv/\(HTMLExporter.slug(for: conv))/search.js"), encoding: .utf8)
    #expect(shard.contains("FIG_SEARCH_SHARDS"))
    #expect(shard.contains("第一页文本"))
    #expect(shard.contains("第二页文本"))
    #expect(shard.contains("[3,2,")) // 第二页消息记录在第 2 页

    let manifest = try String(contentsOf: outDir.appendingPathComponent("manifest.json"), encoding: .utf8)
    #expect(manifest.contains("\"version\" : 2"))
    #expect(manifest.contains("\"page_break_mode\" : \"count\""))
    #expect(manifest.contains("\"embed_images\" : false"))
    #expect(manifest.contains("\"total_bytes\""))
}

@Test func htmlExportSupportsDayMonthPaginationAndDateFiltering() throws {
    let dir = try tempDir("fig-export-dates")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "日期分页", lastTimestamp: 4000, sortTimestamp: 4000)
    let jan15 = makeTimestamp(year: 2026, month: 1, day: 15)
    let jan16 = makeTimestamp(year: 2026, month: 1, day: 16)
    let feb15 = makeTimestamp(year: 2026, month: 2, day: 15)
    try insertMessage(store: store, convID: convID, localID: 1, category: "text", searchText: "一月十五", payloadJSON: MessageDecoderJSON.text("一月十五"), createTime: jan15, rawType: 1)
    try insertMessage(store: store, convID: convID, localID: 2, category: "text", searchText: "一月十六", payloadJSON: MessageDecoderJSON.text("一月十六"), createTime: jan16, rawType: 1)
    try insertMessage(store: store, convID: convID, localID: 3, category: "text", searchText: "二月十五", payloadJSON: MessageDecoderJSON.text("二月十五"), createTime: feb15, rawType: 1)
    let conv = try #require(try store.conversation(id: convID))

    let dayOut = dir.appendingPathComponent("day")
    let dayResult = try HTMLExporter(store: store).export(
        conversations: [conv], to: dayOut,
        options: HTMLExportOptions(pageBreakMode: .day)
    )
    #expect(dayResult.pages.map(\.messageCount) == [1, 1, 1])

    let monthOut = dir.appendingPathComponent("month")
    let monthResult = try HTMLExporter(store: store).export(
        conversations: [conv], to: monthOut,
        options: HTMLExportOptions(pageBreakMode: .month)
    )
    #expect(monthResult.pages.map(\.messageCount) == [2, 1])

    let filteredOut = dir.appendingPathComponent("filtered")
    let start = Int64(jan16 - 12 * 3600)
    let end = start + 86_400 - 1
    let filtered = try HTMLExporter(store: store).export(
        conversations: [conv], to: filteredOut,
        options: HTMLExportOptions(startTimestamp: start, endTimestamp: end)
    )
    #expect(filtered.totalMessages == 1)
    let filteredPage = try String(contentsOf: filteredOut.appendingPathComponent(filtered.pages[0].relativePath), encoding: .utf8)
    #expect(filteredPage.contains("一月十六"))
    #expect(!filteredPage.contains("一月十五"))
    #expect(!filteredPage.contains("二月十五"))
}

@Test func htmlExportMediaTogglesAndLinkTargets() throws {
    let dir = try tempDir("fig-export-toggles")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "开关测试", lastTimestamp: 2000, sortTimestamp: 2000)
    let imageData = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])
    let storedImage = try store.media.storeData(imageData, ext: "jpg")
    let imageAttachment = FigAttachment(kind: "image", sha256: storedImage.sha256, storedRelPath: storedImage.relativePath, size: storedImage.size, mime: "image/jpeg", status: "present")
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: "{}", createTime: 1000, attachments: [imageAttachment], rawType: 3)
    let fileData = Data("hello".utf8)
    let storedFile = try store.media.storeData(fileData, ext: "txt")
    let fileAttachment = FigAttachment(kind: "file", sha256: storedFile.sha256, storedRelPath: storedFile.relativePath, size: storedFile.size, mime: "text/plain", originalName: "note.txt", status: "present")
    try insertMessage(store: store, convID: convID, localID: 2, category: "file", searchText: "note.txt", payloadJSON: #"{"title":"note.txt"}"#, createTime: 1100, attachments: [fileAttachment], rawType: (6 << 32) | 49)
    let linkPayload = #"{"title":"例子","des":"描述","url":"https://example.com/a?b=1"}"#
    try insertMessage(store: store, convID: convID, localID: 3, category: "link", searchText: "例子 描述", payloadJSON: linkPayload, createTime: 1200, rawType: (5 << 32) | 49)
    let conv = try #require(try store.conversation(id: convID))

    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(includeImages: false, includeFiles: false)
    )
    let page = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    #expect(page.contains("[图片未导出]"))
    #expect(page.contains("[文件未导出]"))
    #expect(!FileManager.default.fileExists(atPath: outDir.appendingPathComponent("media/\(storedImage.sha256).jpg").path))
    #expect(!FileManager.default.fileExists(atPath: outDir.appendingPathComponent("files/note.txt").path))
    #expect(page.contains("href=\"https://example.com/a?b=1\""))
    #expect(page.contains("target=\"_blank\""))
    #expect(page.contains("rel=\"noopener noreferrer\""))

    let withFilesOut = dir.appendingPathComponent("export-files")
    let withFiles = try HTMLExporter(store: store).export(
        conversations: [conv], to: withFilesOut,
        options: HTMLExportOptions(includeImages: false)
    )
    let page2 = try String(contentsOf: withFilesOut.appendingPathComponent(withFiles.pages[0].relativePath), encoding: .utf8)
    #expect(page2.contains("files/note.txt"))
    #expect(page2.contains("target=\"_blank\""))
    #expect(page2.contains(">下载<"))
}


@Test func htmlExportInlineAssetsProducesStandalonePage() throws {
    let dir = try tempDir("fig-export-inline")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "单文件", lastTimestamp: 1000, sortTimestamp: 1000)
    try insertMessage(store: store, convID: convID, localID: 1, category: "text", searchText: "独立页面", payloadJSON: MessageDecoderJSON.text("独立页面"), createTime: 1000, rawType: 1)
    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(
        conversations: [conv], to: outDir,
        options: HTMLExportOptions(embedImages: true, inlineAssets: true)
    )
    let page = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    #expect(page.contains("<style>"))
    #expect(page.contains("<script>"))
    #expect(page.contains(".chat-window"))
    #expect(page.contains("var applyMsgSearch"))
    #expect(!page.contains("assets/style.css"))
    #expect(!page.contains("assets/search-manifest.js"))
    #expect(page.contains("'unsafe-inline'"))
    let index = try String(contentsOf: outDir.appendingPathComponent("index.html"), encoding: .utf8)
    #expect(index.contains("<style>"))
    #expect(index.contains("var applyIndexSearch"))
    #expect(!index.contains("assets/app.js"))
    let manifest = try String(contentsOf: outDir.appendingPathComponent("manifest.json"), encoding: .utf8)
    #expect(manifest.contains("\"inline_assets\" : true"))
}

@Test func htmlExportMarksOCRSearchResultsAndPageSearch() throws {
    let dir = try tempDir("fig-export-ocr")
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = try makeStore(accountDirectory: dir.appendingPathComponent("account"))
    let convID = try store.upsertConversation(username: "wxid_friend", kind: "friend", displayName: "图片搜索", lastTimestamp: 2000, sortTimestamp: 2000)

    let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5])
    let storedImage = try store.media.storeData(jpeg, ext: "jpg")
    let ocrText = "图片中显示的发票号码 123456"
    let imageAttachment = FigAttachment(
        kind: "image", sha256: storedImage.sha256, storedRelPath: storedImage.relativePath,
        size: storedImage.size, mime: "image/jpeg", status: "present", ocrText: ocrText
    )
    try insertMessage(store: store, convID: convID, localID: 1, category: "image", searchText: "", payloadJSON: "{}", createTime: 1000, attachments: [imageAttachment], rawType: 3)
    try insertMessage(store: store, convID: convID, localID: 2, category: "text", searchText: "普通文本", payloadJSON: MessageDecoderJSON.text("普通文本"), createTime: 2000, rawType: 1)

    let conv = try #require(try store.conversation(id: convID))
    let outDir = dir.appendingPathComponent("export")
    let result = try HTMLExporter(store: store).export(conversations: [conv], to: outDir)

    let page = try String(contentsOf: outDir.appendingPathComponent(result.pages[0].relativePath), encoding: .utf8)
    #expect(page.contains("data-ocr=\"\(ocrText)\""))
    #expect(page.contains("class=\"ocr-source-tag\""))
    #expect(page.contains("匹配文字来自图片 OCR 识别"))

    let appJS = try String(contentsOf: outDir.appendingPathComponent("assets/app.js"), encoding: .utf8)
    #expect(appJS.contains("gsp-ocr-badge"))
    #expect(appJS.contains("m[6]"))
    #expect(appJS.contains("ocrMatch"))
    #expect(appJS.contains("ocr-search-hit"))
    #expect(appJS.contains("data-ocr"))

    let css = try String(contentsOf: outDir.appendingPathComponent("assets/style.css"), encoding: .utf8)
    #expect(css.contains(".gsp-ocr-badge"))
    #expect(css.contains(".msg.ocr-search-hit .ocr-source-tag"))
    #expect(css.contains(".msg.hash-target::before"))
    #expect(css.contains("@keyframes hash-flash"))
    #expect(!css.contains("hash-pulse"))

    let shard = try String(contentsOf: outDir.appendingPathComponent("conv/\(HTMLExporter.slug(for: conv))/search.js"), encoding: .utf8)
    let prefix = "(window.__FIG_SEARCH_SHARDS=window.__FIG_SEARCH_SHARDS||{})[\(convID)] = "
    #expect(shard.hasPrefix(prefix))
    let jsonText = String(shard.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines).dropLast())
    let obj = try #require(try JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any])
    let entries = try #require(obj["messages"] as? [[Any]])
    #expect(entries.count == 2)
    let imageEntry = try #require(entries.first { ($0[5] as? String) == "image" })
    let textEntry = try #require(entries.first { ($0[5] as? String) == "text" })
    #expect((imageEntry[6] as? String) == ocrText)
    #expect((textEntry[6] as? String) == "")
}
