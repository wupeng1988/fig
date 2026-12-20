import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import FigCore

public struct HTMLExportOptions: Sendable {
    /// 每页消息条数（主要分页规则，默认 100）。
    public var messagesPerPage: Int
    /// 可选的单页字节上限（仅作为安全阈值；默认 nil 表示不做字节切分）。
    public var pageSizeLimitBytes: Int?
    public var embedImages: Bool
    public var includeMedia: Bool
    public var exportTitle: String?

    public init(
        messagesPerPage: Int = 100,
        pageSizeLimitBytes: Int? = nil,
        embedImages: Bool = true,
        includeMedia: Bool = true,
        exportTitle: String? = nil
    ) {
        self.messagesPerPage = max(1, messagesPerPage)
        if let pageSizeLimitBytes {
            self.pageSizeLimitBytes = max(16 * 1024, pageSizeLimitBytes)
        } else {
            self.pageSizeLimitBytes = nil
        }
        self.embedImages = embedImages
        self.includeMedia = includeMedia
        self.exportTitle = exportTitle
    }
}

public struct ExportedPage: Equatable, Sendable {
    public let conversationID: Int64
    public let conversationName: String
    public let relativePath: String
    public let pageIndex: Int
    public let messageCount: Int
    public let firstTimestamp: Int64
    public let lastTimestamp: Int64
    public let byteSize: Int
}

public struct HTMLExportResult: Equatable, Sendable {
    public let outputDirectory: URL
    public let indexPath: String
    public let pages: [ExportedPage]
    public let totalMessages: Int
    public let warnings: [String]
}

public final class HTMLExporter {
    private let store: ArchiveStore
    private let fileManager = FileManager.default

    public init(store: ArchiveStore) {
        self.store = store
    }

    public func export(
        conversations: [Conversation],
        to outputDirectory: URL,
        options: HTMLExportOptions = HTMLExportOptions(),
        progress: (Int, Int, String) -> Void = { _, _, _ in }
    ) throws -> HTMLExportResult {
        let fm = fileManager
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDirectory.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDirectory.appendingPathComponent("files"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDirectory.appendingPathComponent("media"), withIntermediateDirectories: true)
        try fm.createDirectory(at: outputDirectory.appendingPathComponent("avatars"), withIntermediateDirectories: true)

        try Self.stylesheet.write(
            to: outputDirectory.appendingPathComponent("assets/style.css"),
            atomically: true,
            encoding: .utf8
        )
        try Self.script.write(
            to: outputDirectory.appendingPathComponent("assets/app.js"),
            atomically: true,
            encoding: .utf8
        )

        var state = ExportState(outputDirectory: outputDirectory, options: options)
        var pages: [ExportedPage] = []
        var indexSections: [String] = []
        var totalMessages = 0
        let totalCount = conversations.reduce(0) { $0 + ((try? store.messageCount(conversationID: $1.id)) ?? 0) }
        var processed = 0

        for conversation in conversations {
            let messages = try store.allMessages(conversationID: conversation.id)
            totalMessages += messages.count
            let slug = Self.slug(for: conversation)
            let convDir = outputDirectory.appendingPathComponent("conv/\(slug)", isDirectory: true)
            try fm.createDirectory(at: convDir, withIntermediateDirectories: true)

            var rendered: [(message: StoredMessage, html: String)] = []
            rendered.reserveCapacity(messages.count)
            var lastDayKey = ""
            for message in messages {
                processed += 1
                if processed % 50 == 0 {
                    progress(processed, max(totalCount, 1), "正在渲染：\(conversation.displayName)")
                }
                var html = try renderMessage(message, conversation: conversation, state: &state, rootPrefix: "../../")
                let dayKey = Self.dayKey(message.createTime)
                if dayKey != lastDayKey {
                    html = Self.dateDividerHTML(message.createTime) + "\n" + html
                    lastDayKey = dayKey
                }
                rendered.append((message, html))
            }

            let chunks = Self.paginate(
                rendered: rendered,
                messagesPerPage: options.messagesPerPage,
                sizeLimit: options.pageSizeLimitBytes,
                baseOverhead: Self.pageOverheadBytes
            )
            var convPages: [ExportedPage] = []
            for (offset, chunk) in chunks.enumerated() {
                let pageIndex = offset + 1
                let totalPages = chunks.count
                let fileName = String(format: "part-%04d.html", pageIndex)
                let relative = "conv/\(slug)/\(fileName)"
                let prevHref: String? = pageIndex > 1 ? String(format: "part-%04d.html", pageIndex - 1) : nil
                let nextHref: String? = pageIndex < totalPages ? String(format: "part-%04d.html", pageIndex + 1) : nil
                let html = Self.pageHTML(
                    conversation: conversation,
                    messages: chunk.map { $0.message },
                    renderedMessages: chunk.map { $0.html },
                    pageIndex: pageIndex,
                    totalPages: totalPages,
                    prevHref: prevHref,
                    nextHref: nextHref,
                    rootPrefix: "../../"
                )
                let data = Data(html.utf8)
                try data.write(to: convDir.appendingPathComponent(fileName), options: .atomic)
                if let limit = options.pageSizeLimitBytes, data.count > limit {
                    state.warnings.append("页面 \(relative) 大小 \(data.count) 字节，超过单页上限 \(limit)（单条消息不拆分）")
                }
                let page = ExportedPage(
                    conversationID: conversation.id,
                    conversationName: conversation.displayName,
                    relativePath: relative,
                    pageIndex: pageIndex,
                    messageCount: chunk.count,
                    firstTimestamp: chunk.first?.message.createTime ?? 0,
                    lastTimestamp: chunk.last?.message.createTime ?? 0,
                    byteSize: data.count
                )
                convPages.append(page)
                pages.append(page)
            }
            var indexState = ExportState(outputDirectory: outputDirectory, options: options)
            let indexAvatar = avatarElement(
                username: conversation.username,
                displayName: conversation.displayName,
                sha: conversation.avatarSha256,
                rootPrefix: "",
                state: &indexState
            )
            indexSections.append(Self.indexSectionHTML(
                conversation: conversation,
                pages: convPages,
                avatarHTML: indexAvatar,
                rootPrefix: ""
            ))
            progress(processed, max(totalCount, 1), "已导出：\(conversation.displayName)")
        }

        let indexHTML = Self.indexHTML(title: options.exportTitle ?? "微信聊天记录导出", sections: indexSections, totalMessages: totalMessages, totalPages: pages.count)
        let indexURL = outputDirectory.appendingPathComponent("index.html")
        try Data(indexHTML.utf8).write(to: indexURL, options: .atomic)

        let manifest = Self.manifestJSON(pages: pages, totalMessages: totalMessages)
        try Data(manifest.utf8).write(to: outputDirectory.appendingPathComponent("manifest.json"), options: .atomic)

        return HTMLExportResult(
            outputDirectory: outputDirectory,
            indexPath: "index.html",
            pages: pages,
            totalMessages: totalMessages,
            warnings: state.warnings
        )
    }

    // MARK: - State

    private struct ExportState {
        let outputDirectory: URL
        let options: HTMLExportOptions
        var copiedFiles: [String: String] = [:]   // source relative path / sha -> export relative path
        var copiedAvatars: Set<String> = []
        var fileNamesUsed: Set<String> = []
        var warnings: [String] = []
    }

    // MARK: - Message rendering

    private func renderMessage(_ message: StoredMessage, conversation: Conversation, state: inout ExportState, rootPrefix: String) throws -> String {
        let payload = Self.decodeJSON(message.payloadJSON)
        let body: String
        switch message.category {
        case MessageCategory.text:
            body = Self.escape((payload["text"] as? String) ?? message.searchText).replacingOccurrences(of: "\n", with: "<br>")
        case MessageCategory.image:
            body = renderImage(message, state: &state, rootPrefix: rootPrefix)
        case MessageCategory.voice:
            body = renderVoice(message, payload: payload, state: &state, rootPrefix: rootPrefix)
        case MessageCategory.video:
            body = renderVideo(message, state: &state, rootPrefix: rootPrefix)
        case MessageCategory.file:
            body = renderFile(message, payload: payload, state: &state, rootPrefix: rootPrefix)
        case MessageCategory.sticker:
            body = renderSticker(message, state: &state, rootPrefix: rootPrefix)
        case MessageCategory.link:
            body = renderLink(payload)
        case MessageCategory.card:
            body = renderCard(payload)
        case MessageCategory.call:
            body = "📞 通话"
        case MessageCategory.revoke:
            body = Self.escape((payload["text"] as? String) ?? "撤回了一条消息")
        case MessageCategory.system:
            body = Self.escape((payload["text"] as? String) ?? message.searchText)
        default:
            let preview = (payload["raw_preview"] as? String) ?? ""
            body = "<span class=\"muted\">[未知消息类型 \(message.typeRaw)]</span>" + (preview.isEmpty ? "" : "<pre class=\"raw\">\(Self.escape(preview))</pre>")
        }

        let sender: String
        if message.direction == "outgoing" {
            sender = "我"
        } else if message.senderUsername.isEmpty || message.direction == "system" {
            sender = "系统"
        } else {
            sender = displayName(for: message.senderUsername, conversation: conversation)
        }
        let time = Self.formatTime(message.createTime)
        let cls = message.direction == "outgoing" ? "outgoing" : (message.direction == "system" ? "system" : "incoming")
        let avatarHTML: String
        if message.direction == "system" {
            avatarHTML = ""
        } else {
            let sha = (try? store.avatarSha(for: message.senderUsername)) ?? (message.senderUsername == conversation.username ? conversation.avatarSha256 : nil)
            avatarHTML = avatarElement(username: message.senderUsername, displayName: sender, sha: sha, rootPrefix: rootPrefix, state: &state)
        }
        return """
        <article class="msg \(cls)" id="m-\(message.id)" data-mid="\(message.id)" data-cat="\(Self.escape(message.category))">
          \(avatarHTML)
          <div class="msg-content">
            <div class="meta"><span class="sender">\(Self.escape(sender))</span><time>\(Self.escape(time))</time><button class="copy-btn" type="button" title="复制文本">复制</button></div>
            <div class="bubble">\(body)</div>
          </div>
        </article>
        """
    }

    private func avatarElement(username: String, displayName: String, sha: String?, rootPrefix: String, state: inout ExportState) -> String {
        let fm = fileManager
        if let sha, !sha.isEmpty {
            let source = store.media.url(for: MediaStore.relativePath(hash: sha, ext: "jpg"))
            if fm.fileExists(atPath: source.path) {
                let rel = "avatars/\(sha).jpg"
                let dest = state.outputDirectory.appendingPathComponent(rel)
                if !state.copiedAvatars.contains(sha) {
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !fm.fileExists(atPath: dest.path) {
                        try? fm.copyItem(at: source, to: dest)
                    }
                    state.copiedAvatars.insert(sha)
                }
                if fm.fileExists(atPath: dest.path) {
                    return "<img class=\"avatar\" src=\"\(rootPrefix)\(rel)\" alt=\"\(Self.escape(displayName))\">"
                }
            }
        }
        let palette = ["#4f8ef7", "#34c759", "#ff9500", "#af52de", "#ff2d55", "#5ac8fa", "#5856d6", "#a2845e"]
        var hash = 0
        for b in username.utf8 { hash = (hash &* 31 &+ Int(b)) & 0x7FFFFFFF }
        let color = palette[hash % palette.count]
        let initial = String(displayName.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
        return "<div class=\"avatar avatar-fallback\" style=\"background:\(color)\">\(Self.escape(initial.isEmpty ? "?" : initial))</div>"
    }

    private func renderImage(_ message: StoredMessage, state: inout ExportState, rootPrefix: String) -> String {
        guard state.options.includeMedia else { return "<div class=\"missing\">[图片未包含]</div>" }
        guard let attachment = message.attachments.first(where: { $0.kind == "image" && ($0.status == "present" || $0.status == "thumb") && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[图片不可用]</div>"
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        guard let data = try? Data(contentsOf: url) else {
            return "<div class=\"missing\">[图片不可用]</div>"
        }
        if state.options.embedImages {
            let detected = Self.sniffImageMime(data) ?? (attachment.mime.hasPrefix("image/") ? attachment.mime : "image/jpeg")
            let prepared = Self.prepareImageForHTML(data: data, mime: detected)
            let base64 = prepared.data.base64EncodedString()
            let sizeAttrs = attachment.width.map { " width=\"\($0)\"" } ?? ""
            return "<img loading=\"lazy\" class=\"msg-image\" alt=\"图片\" src=\"data:\(prepared.mime);base64,\(base64)\"\(sizeAttrs)>"
        }
        let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: "image.\(url.pathExtension)", folder: "media", state: &state)
        if let copied {
            return "<img class=\"msg-image\" alt=\"图片\" src=\"\(rootPrefix)\(copied)\">"
        }
        return "<div class=\"missing\">[图片不可用]</div>"
    }

    private func renderVoice(_ message: StoredMessage, payload: [String: Any], state: inout ExportState, rootPrefix: String) -> String {
        guard let attachment = message.attachments.first(where: { $0.kind == "voice" && $0.status == "present" && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[语音不可用]</div>"
        }
        var parts: [String] = []
        if !attachment.transcription.isEmpty {
            parts.append("<div class=\"transcript\">\(Self.escape(attachment.transcription))</div>")
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        if state.options.includeMedia,
           let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: "voice.\(url.pathExtension)", folder: "media", state: &state) {
            parts.append("<audio controls preload=\"metadata\" src=\"\(rootPrefix)\(copied)\"></audio>")
            parts.append("<div><a href=\"\(rootPrefix)\(copied)\" download>下载语音</a></div>")
        } else {
            parts.append("<div class=\"missing\">[语音文件未包含]</div>")
        }
        return parts.joined(separator: "\n")
    }

    private func renderVideo(_ message: StoredMessage, state: inout ExportState, rootPrefix: String) -> String {
        guard let attachment = message.attachments.first(where: { $0.kind == "video" && $0.status == "present" && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[视频不可用]</div>"
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        if state.options.includeMedia,
           let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: "video.\(url.pathExtension)", folder: "media", state: &state) {
            var poster = ""
            if let thumb = message.attachments.first(where: { $0.role == "thumb" && $0.status == "present" && $0.storedRelPath != nil }),
               let data = try? Data(contentsOf: store.media.url(for: thumb.storedRelPath!)) {
                let mime = thumb.mime.isEmpty ? "image/jpeg" : thumb.mime
                poster = " poster=\"data:\(mime);base64,\(data.base64EncodedString())\""
            }
            return """
            <video controls preload="metadata"\(poster) src="\(rootPrefix)\(copied)"></video>
            <div><a href="\(rootPrefix)\(copied)" download>下载视频</a></div>
            """
        }
        return "<div class=\"missing\">[视频文件未包含]</div>"
    }

    private func renderFile(_ message: StoredMessage, payload: [String: Any], state: inout ExportState, rootPrefix: String) -> String {
        let title = (payload["title"] as? String) ?? ""
        let fallbackName = title.isEmpty ? "文件" : title
        guard let attachment = message.attachments.first(where: { $0.kind == "file" }), attachment.status == "present",
              let rel = attachment.storedRelPath else {
            return "<div class=\"file-card missing\">📄 \(Self.escape(fallbackName)) <span class=\"muted\">[文件不可用]</span></div>"
        }
        let url = store.media.url(for: rel)
        let name = attachment.originalName.isEmpty ? fallbackName : attachment.originalName
        if let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: name, folder: "files", state: &state) {
            let sizeText = attachment.size > 0 ? " <span class=\"muted\">(\(Self.formatBytes(attachment.size)))</span>" : ""
            return "<div class=\"file-card\">📄 <a href=\"\(rootPrefix)\(copied)\" download>\(Self.escape(name))</a>\(sizeText)</div>"
        }
        return "<div class=\"file-card missing\">📄 \(Self.escape(name)) <span class=\"muted\">[文件导出失败]</span></div>"
    }

    private func renderSticker(_ message: StoredMessage, state: inout ExportState, rootPrefix: String) -> String {
        guard let attachment = message.attachments.first(where: { $0.kind == "sticker" && ($0.status == "present" || $0.status == "thumb") && $0.storedRelPath != nil }),
              let data = try? Data(contentsOf: store.media.url(for: attachment.storedRelPath!)) else {
            return "<div class=\"missing\">[动画表情不可用]</div>"
        }
        let mime = attachment.mime.isEmpty ? "image/gif" : attachment.mime
        return "<img class=\"msg-sticker\" alt=\"动画表情\" src=\"data:\(mime);base64,\(data.base64EncodedString())\">"
    }

    private func renderLink(_ payload: [String: Any]) -> String {
        let title = Self.escape((payload["title"] as? String) ?? "链接")
        let des = Self.escape((payload["des"] as? String) ?? "")
        let url = (payload["url"] as? String) ?? ""
        var html = "<div class=\"link-card\"><div class=\"link-title\">\(title)</div>"
        if !des.isEmpty { html += "<div class=\"link-desc\">\(des)</div>" }
        if let safe = Self.safeURL(url) {
            html += "<div><a href=\"\(Self.escape(safe))\" rel=\"noopener noreferrer\">\(Self.escape(safe))</a></div>"
        } else if !url.isEmpty {
            html += "<div class=\"muted\">\(Self.escape(url))</div>"
        }
        html += "</div>"
        return html
    }

    private func renderCard(_ payload: [String: Any]) -> String {
        let title = (payload["title"] as? String) ?? ""
        let des = (payload["des"] as? String) ?? ""
        let nickname = (payload["nickname"] as? String) ?? ""
        let label = (payload["label"] as? String) ?? ""
        let poiname = (payload["poiname"] as? String) ?? ""
        let parts = [title, des, nickname, label, poiname].filter { !$0.isEmpty }.map(Self.escape)
        let text = parts.isEmpty ? "[卡片消息]" : parts.joined(separator: "<br>")
        return "<div class=\"card\">\(text)</div>"
    }

    // MARK: - HTML helpers / image compression

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let dayLabelFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 EEEE"
        return f
    }()

    static func dayKey(_ ts: Int64) -> String {
        guard ts > 0 else { return "" }
        return dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    static func dateDividerHTML(_ ts: Int64) -> String {
        let label = ts > 0 ? dayLabelFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts))) : ""
        return "<div class=\"date-divider\"><span>\(escape(label))</span></div>"
    }

    private static func encodeImage(_ image: CGImage, type: CFString, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), data.length > 0 else { return nil }
        return data as Data
    }

    /// 缩放/压缩内嵌图片，避免单页 HTML 因原图 base64 变得过大；GIF/小图保持原样。
    static func prepareImageForHTML(data: Data, mime: String) -> (data: Data, mime: String) {
        if mime == "image/gif" { return (data, mime) }
        if data.count < 250_000 { return (data, mime) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return (data, mime) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let resized = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return (data, mime) }
        let jpeg = encodeImage(resized, type: UTType.jpeg.identifier as CFString, quality: 0.82)
        let png = encodeImage(resized, type: UTType.png.identifier as CFString)
        var best: (Data, String)? = nil
        if let jpeg, jpeg.count < data.count { best = (jpeg, "image/jpeg") }
        if let png, png.count < data.count, png.count < (best?.0.count ?? Int.max) { best = (png, "image/png") }
        if let best { return best }
        return (data, mime)
    }

    // MARK: - Copy files

    private func copyToExport(url: URL, sha: String?, originalName: String, folder: String, state: inout ExportState) throws -> String {
        let key = folder + ":" + (sha ?? url.path)
        if let existing = state.copiedFiles[key] { return existing }
        let dir = state.outputDirectory.appendingPathComponent(folder, isDirectory: true)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        var name = Self.sanitizeFileName(originalName)
        if name.isEmpty { name = "file" }
        if state.fileNamesUsed.contains(name.lowercased()) {
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            let suffix = String((sha ?? UUID().uuidString).prefix(8))
            name = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
        }
        var counter = 1
        var candidate = name
        while state.fileNamesUsed.contains(candidate.lowercased()) {
            let ext = (name as NSString).pathExtension
            let stem = (name as NSString).deletingPathExtension
            candidate = ext.isEmpty ? "\(stem)-\(counter)" : "\(stem)-\(counter).\(ext)"
            counter += 1
        }
        let destination = dir.appendingPathComponent(candidate)
        try fileManager.copyItem(at: url, to: destination)
        state.fileNamesUsed.insert(candidate.lowercased())
        let rel = "\(folder)/\(candidate)"
        state.copiedFiles[key] = rel
        return rel
    }

    // MARK: - Pagination

    private static let pageOverheadBytes = 3600

    private static func paginate(
        rendered: [(message: StoredMessage, html: String)],
        messagesPerPage: Int,
        sizeLimit: Int?,
        baseOverhead: Int
    ) -> [[(message: StoredMessage, html: String)]] {
        guard !rendered.isEmpty else { return [[]] }
        var pages: [[(message: StoredMessage, html: String)]] = []
        var current: [(message: StoredMessage, html: String)] = []
        var currentSize = baseOverhead
        let maxMessages = max(1, messagesPerPage)
        for item in rendered {
            let itemSize = Data(item.html.utf8).count + 16
            let countReached = current.count >= maxMessages
            let sizeReached = sizeLimit.map { currentSize + itemSize > $0 } ?? false
            if !current.isEmpty && (countReached || sizeReached) {
                pages.append(current)
                current = []
                currentSize = baseOverhead
            }
            current.append(item)
            currentSize += itemSize
        }
        if !current.isEmpty { pages.append(current) }
        return pages
    }

    // MARK: - Templates

    private static func pageHTML(
        conversation: Conversation,
        messages: [StoredMessage],
        renderedMessages: [String],
        pageIndex: Int,
        totalPages: Int,
        prevHref: String?,
        nextHref: String?,
        rootPrefix: String
    ) -> String {
        let firstTime = messages.first.map { formatTime($0.createTime) } ?? ""
        let lastTime = messages.last.map { formatTime($0.createTime) } ?? ""
        let prevLink = prevHref.map { "<a class=\"pager-btn\" href=\"\($0)\">← 上一页</a>" } ?? "<span class=\"pager-btn disabled\">← 上一页</span>"
        let nextLink = nextHref.map { "<a class=\"pager-btn\" href=\"\($0)\">下一页 →</a>" } ?? "<span class=\"pager-btn disabled\">下一页 →</span>"
        let rangeText = firstTime.isEmpty ? "" : "\(firstTime) ~ \(lastTime)"
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(conversation.displayName)) - 第 \(pageIndex) 页</title>
        <link rel="stylesheet" href="\(rootPrefix)assets/style.css">
        </head>
        <body class="chat-page">
        <div class="chat-window">
        <header class="topbar">
          <div class="topbar-inner">
            <a class="index-link" href="\(rootPrefix)index.html">← 返回索引</a>
            <div class="title-block">
              <h1>\(escape(conversation.displayName))</h1>
              <div class="sub">第 \(pageIndex) / \(totalPages) 页 · 本页 \(messages.count) 条 · \(escape(rangeText))</div>
            </div>
            <div class="top-tools">
              <input id="msg-search" class="search-input" type="search" placeholder="搜索本页消息…" aria-label="搜索本页消息">
              <div class="pager">\(prevLink)<span class="pager-page">\(pageIndex) / \(totalPages)</span>\(nextLink)</div>
            </div>
          </div>
        </header>
        <div id="search-info" class="search-info" hidden></div>
        <main class="messages" id="messages">
        \(renderedMessages.joined(separator: "\n"))
        </main>
        <footer class="chat-footer">
          <span class="sub">本页 \(messages.count) 条消息 · \(escape(rangeText))</span>
          <nav class="pager">\(prevLink)<a class="pager-btn" href="\(rootPrefix)index.html">索引</a>\(nextLink)</nav>
        </footer>
        </div>
        <button id="back-to-top" class="back-to-top" type="button" title="回到顶部" aria-label="回到顶部">↑</button>
        <script src="\(rootPrefix)assets/app.js"></script>
        </body>
        </html>
        """
    }

    private static func indexSectionHTML(conversation: Conversation, pages: [ExportedPage], avatarHTML: String, rootPrefix: String) -> String {
        var items = ""
        for page in pages {
            let range = page.firstTimestamp > 0 ? "\(formatTime(page.firstTimestamp)) ~ \(formatTime(page.lastTimestamp))" : ""
            items += """
            <li class="page-item" data-search="\(escape("第 \(page.pageIndex) 页 \(range) \(page.messageCount) 条"))"><a href="\(rootPrefix)\(page.relativePath)">
              <span class="page-no">第 \(page.pageIndex) 页</span>
              <span class="page-meta">\(page.messageCount) 条\(range.isEmpty ? "" : " · \(escape(range))") · \(formatBytes(Int64(page.byteSize)))</span>
            </a></li>

            """
        }
        let total = pages.reduce(0) { $0 + $1.messageCount }
        return """
        <section class="index-section" data-search="\(escape(conversation.displayName + " " + conversation.username))">
          <div class="conv-head">
            \(avatarHTML)
            <div class="conv-meta">
              <h2>\(escape(conversation.displayName))</h2>
              <div class="sub">\(escape(conversation.username)) · 共 \(total) 条消息 · \(pages.count) 个页面</div>
            </div>
          </div>
          <ol class="page-list">
        \(items)
          </ol>
        </section>
        """
    }

    private static func indexHTML(title: String, sections: [String], totalMessages: Int, totalPages: Int) -> String {
        """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escape(title))</title>
        <link rel="stylesheet" href="assets/style.css">
        </head>
        <body class="index-page">
        <header class="index-header">
          <h1>\(escape(title))</h1>
          <div class="sub">共 \(totalMessages) 条消息 · \(totalPages) 个页面 · 导出时间 \(escape(formatTime(Int64(Date().timeIntervalSince1970))))</div>
          <input id="index-search" class="search-input index-search" type="search" placeholder="搜索会话或页面…" aria-label="搜索会话或页面">
        </header>
        <main id="index-main">
        \(sections.joined(separator: "\n"))
        </main>
        <script src="assets/app.js"></script>
        </body>
        </html>
        """
    }

    private static func manifestJSON(pages: [ExportedPage], totalMessages: Int) -> String {
        let obj: [String: Any] = [
            "version": 1,
            "total_messages": totalMessages,
            "pages": pages.map { p in
                [
                    "conversation_id": p.conversationID,
                    "conversation": p.conversationName,
                    "path": p.relativePath,
                    "page_index": p.pageIndex,
                    "message_count": p.messageCount,
                    "first_timestamp": p.firstTimestamp,
                    "last_timestamp": p.lastTimestamp,
                    "bytes": p.byteSize,
                ] as [String: Any]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    // MARK: - Helpers

    static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static func sniffImageMime(_ data: Data) -> String? {
        let b = [UInt8](data.prefix(16))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.count >= 6 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return "image/gif" }
        if b.count >= 12, b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 { return "image/webp" }
        return nil
    }

    static func safeURL(_ string: String) -> String? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else { return nil }
        if ["http", "https", "mailto"].contains(scheme) { return trimmed }
        return nil
    }

    static func sanitizeFileName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\0\n\r\t")
        var cleaned = name.components(separatedBy: invalid).joined(separator: "_")
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 120 {
            let ext = (cleaned as NSString).pathExtension
            let stem = (cleaned as NSString).deletingPathExtension
            cleaned = String(stem.prefix(100)) + (ext.isEmpty ? "" : ".\(ext)")
        }
        return cleaned
    }

    static func slug(for conversation: Conversation) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|\0\n\r\t ")
        let cleaned = conversation.username.components(separatedBy: invalid).joined(separator: "_")
        let safe = cleaned.isEmpty ? "conv" : cleaned
        return "\(conversation.id)-\(safe.prefix(60))"
    }

    static func formatTime(_ ts: Int64) -> String {
        guard ts > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(ts))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024)
    }

    static func decodeJSON(_ string: String) -> [String: Any] {
        guard let data = string.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private func displayName(for username: String, conversation: Conversation) -> String {
        if username == conversation.username { return conversation.displayName }
        if let row = try? store.db.queryOne(
            "SELECT display_name, remark, nick_name FROM contact WHERE username = ?",
            [.text(username)]
        ) {
            if let d = row.string(0), !d.isEmpty, d != username { return d }
            if let r = row.string(1), !r.isEmpty { return r }
            if let n = row.string(2), !n.isEmpty { return n }
        }
        return username
    }

    private static let stylesheet = #"""
    :root {
      color-scheme: light dark;
      --bg: #ececec;
      --panel: #ffffff;
      --card: #ffffff;
      --text: #1f2328;
      --muted: #6b7280;
      --border: #e3e5e8;
      --accent: #07c160;
      --accent-strong: #06ad56;
      --out: #95ec69;
      --out-text: #15230f;
      --shadow: 0 1px 3px rgba(0, 0, 0, 0.08);
      --chat-bg: #f5f5f5;
      --chat-border: #d5d9de;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #111315;
        --panel: #1a1d21;
        --card: #20242a;
        --text: #e8eaed;
        --muted: #9aa3ad;
        --border: #2c323a;
        --accent: #2ee07a;
        --accent-strong: #23c968;
        --out: #2a6b47;
        --out-text: #eafff1;
        --shadow: 0 1px 4px rgba(0, 0, 0, 0.35);
        --chat-bg: #16191d;
        --chat-border: #343b44;
      }
    }
    * { box-sizing: border-box; }
    html { scroll-behavior: smooth; }
    body {
      margin: 0;
      background: var(--bg);
      color: var(--text);
      font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", "Helvetica Neue", Arial, sans-serif;
      font-size: 15px;
      line-height: 1.6;
    }
    a { color: var(--accent); text-decoration: none; }
    a:hover { text-decoration: underline; }
    h1, h2 { margin: 0; }
    .sub, .muted { color: var(--muted); font-size: 12px; }
    .hidden { display: none !important; }

    /* chat window frame (模拟微信聊天历史窗口的左右边框) */
    .chat-page {
      background: color-mix(in srgb, var(--bg) 82%, #000 18%);
    }
    .chat-window {
      position: relative;
      max-width: 1040px;
      min-height: 100vh;
      margin: 0 auto;
      background: var(--chat-bg);
      border-left: 1px solid var(--chat-border);
      border-right: 1px solid var(--chat-border);
      box-shadow: 0 0 24px rgba(0, 0, 0, 0.10), inset 1px 0 0 rgba(255, 255, 255, 0.35);
    }
    @media (prefers-color-scheme: dark) {
      .chat-window {
        box-shadow: 0 0 24px rgba(0, 0, 0, 0.45), inset 1px 0 0 rgba(255, 255, 255, 0.04);
      }
    }

    /* top bar */
    .topbar {
      position: sticky;
      top: 0;
      z-index: 50;
      background: color-mix(in srgb, var(--panel) 88%, transparent);
      backdrop-filter: blur(14px);
      -webkit-backdrop-filter: blur(14px);
      border-bottom: 1px solid var(--border);
    }
    .topbar-inner {
      max-width: 100%;
      margin: 0 auto;
      padding: 10px 16px;
      display: flex;
      align-items: center;
      gap: 14px;
      flex-wrap: wrap;
    }
    .index-link {
      font-size: 13px;
      white-space: nowrap;
      color: var(--accent);
    }
    .title-block { flex: 1 1 240px; min-width: 0; }
    .title-block h1 {
      font-size: 17px;
      font-weight: 700;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }
    .top-tools { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
    .search-input {
      width: 200px;
      max-width: 58vw;
      padding: 6px 12px;
      border-radius: 999px;
      border: 1px solid var(--border);
      background: var(--card);
      color: var(--text);
      font-size: 13px;
      outline: none;
      transition: border-color 0.15s, box-shadow 0.15s;
    }
    .search-input:focus {
      border-color: var(--accent);
      box-shadow: 0 0 0 3px color-mix(in srgb, var(--accent) 20%, transparent);
    }
    .pager { display: flex; align-items: center; gap: 6px; font-size: 13px; }
    .pager-btn {
      display: inline-flex;
      align-items: center;
      padding: 4px 10px;
      border-radius: 8px;
      border: 1px solid var(--border);
      background: var(--card);
      color: var(--text);
      white-space: nowrap;
      line-height: 1.4;
    }
    .pager-btn:hover { border-color: var(--accent); color: var(--accent); text-decoration: none; }
    .pager-btn.disabled { opacity: 0.4; pointer-events: none; }
    .pager-page { color: var(--muted); padding: 0 4px; font-variant-numeric: tabular-nums; }
    .search-info {
      max-width: 100%;
      margin: 8px auto 0;
      padding: 4px 16px;
      font-size: 12px;
      color: var(--muted);
      text-align: center;
    }

    /* message list */
    .messages {
      max-width: 100%;
      margin: 0 auto;
      padding: 16px 16px 40px;
      display: flex;
      flex-direction: column;
      gap: 12px;
    }
    .date-divider {
      text-align: center;
      margin: 8px 0 2px;
    }
    .date-divider span {
      display: inline-block;
      padding: 2px 10px;
      border-radius: 999px;
      background: color-mix(in srgb, var(--panel) 70%, transparent);
      color: var(--muted);
      font-size: 12px;
    }
    .msg {
      display: flex;
      flex-direction: row;
      align-items: flex-start;
      gap: 9px;
      max-width: 78%;
      align-self: flex-start;
      animation: msg-in 0.18s ease-out;
    }
    @keyframes msg-in { from { opacity: 0; transform: translateY(3px); } to { opacity: 1; transform: none; } }
    .msg.outgoing { align-self: flex-end; flex-direction: row-reverse; }
    .msg.system { align-self: center; max-width: 92%; }
    .msg-content { display: flex; flex-direction: column; align-items: flex-start; min-width: 0; max-width: 100%; }
    .msg.outgoing .msg-content { align-items: flex-end; }
    .msg.system .msg-content { align-items: center; }
    .avatar {
      width: 34px;
      height: 34px;
      border-radius: 50%;
      object-fit: cover;
      flex: none;
      box-shadow: var(--shadow);
      background: #ccc;
    }
    .avatar-fallback {
      display: flex;
      align-items: center;
      justify-content: center;
      color: #fff;
      font-weight: 700;
      font-size: 14px;
    }
    .meta {
      display: flex;
      align-items: center;
      gap: 7px;
      color: var(--muted);
      font-size: 11px;
      margin-bottom: 3px;
    }
    .copy-btn {
      border: 0;
      background: transparent;
      color: var(--muted);
      cursor: pointer;
      font-size: 11px;
      padding: 1px 4px;
      border-radius: 4px;
      opacity: 0;
      transition: opacity 0.12s;
    }
    .msg:hover .copy-btn { opacity: 1; }
    .copy-btn:hover { background: var(--border); color: var(--text); }
    .bubble {
      background: var(--card);
      color: var(--text);
      border-radius: 12px;
      padding: 9px 12px;
      max-width: 100%;
      box-shadow: var(--shadow);
      word-break: break-word;
      overflow-wrap: anywhere;
      white-space: normal;
    }
    .msg.outgoing .bubble { background: var(--out); color: var(--out-text); }
    .msg.outgoing .bubble a { color: #0b5f32; }
    .msg.system .bubble {
      background: transparent;
      box-shadow: none;
      color: var(--muted);
      font-size: 12px;
      padding: 2px 8px;
    }
    .msg-image, .msg-sticker {
      max-width: 100%;
      height: auto;
      border-radius: 8px;
      display: block;
      cursor: zoom-in;
    }
    .msg-image { max-height: 420px; object-fit: contain; }
    .msg-sticker { max-width: 170px; }
    video { max-width: min(100%, 420px); border-radius: 8px; display: block; }
    audio { width: 270px; max-width: 100%; }
    .transcript {
      margin-bottom: 6px;
      padding: 6px 8px;
      border-radius: 8px;
      background: color-mix(in srgb, var(--panel) 70%, transparent);
      font-size: 13px;
    }
    .file-card, .link-card, .card {
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 9px 11px;
      background: var(--card);
      max-width: 420px;
    }
    .file-card a { font-weight: 600; }
    .link-title { font-weight: 700; margin-bottom: 3px; }
    .link-desc { color: var(--muted); font-size: 13px; margin: 3px 0 5px; }
    .missing { color: var(--muted); font-style: italic; }
    .raw { white-space: pre-wrap; font-size: 12px; margin: 4px 0 0; }

    /* footer & floating */
    .chat-footer {
      max-width: 100%;
      margin: 0 auto;
      padding: 12px 16px 30px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      flex-wrap: wrap;
      border-top: 1px solid var(--border);
    }
    .back-to-top {
      position: fixed;
      right: 22px;
      bottom: 22px;
      width: 42px;
      height: 42px;
      border-radius: 50%;
      border: 1px solid var(--border);
      background: var(--panel);
      color: var(--text);
      font-size: 18px;
      cursor: pointer;
      box-shadow: 0 4px 14px rgba(0, 0, 0, 0.18);
      opacity: 0;
      pointer-events: none;
      transition: opacity 0.2s;
      z-index: 40;
    }
    .back-to-top.visible { opacity: 1; pointer-events: auto; }
    .back-to-top:hover { border-color: var(--accent); color: var(--accent); }

    /* lightbox */
    .lightbox {
      position: fixed;
      inset: 0;
      z-index: 999;
      background: rgba(0, 0, 0, 0.92);
      display: none;
      align-items: center;
      justify-content: center;
      flex-direction: column;
      padding: 56px 64px 48px;
    }
    .lightbox.open { display: flex; }
    .lightbox img {
      max-width: 100%;
      max-height: 100%;
      border-radius: 6px;
      box-shadow: 0 12px 50px rgba(0, 0, 0, 0.55);
      cursor: zoom-in;
      transition: transform 0.18s ease;
      user-select: none;
    }
    .lightbox img.zoomed { transform: scale(1.6); cursor: zoom-out; }
    .lightbox-toolbar {
      position: absolute;
      top: 14px;
      right: 18px;
      display: flex;
      gap: 8px;
    }
    .lightbox-toolbar button, .lightbox-nav button {
      border: 0;
      border-radius: 8px;
      background: rgba(255, 255, 255, 0.16);
      color: #fff;
      padding: 6px 12px;
      cursor: pointer;
      font-size: 13px;
    }
    .lightbox-toolbar button:hover, .lightbox-nav button:hover { background: rgba(255, 255, 255, 0.28); }
    .lightbox-nav {
      position: absolute;
      inset: 0;
      pointer-events: none;
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0 14px;
    }
    .lightbox-nav button { pointer-events: auto; font-size: 22px; padding: 8px 14px; }
    .lightbox-caption {
      position: absolute;
      bottom: 14px;
      left: 0;
      right: 0;
      text-align: center;
      color: rgba(255, 255, 255, 0.85);
      font-size: 12px;
    }

    /* index page */
    .index-page { padding-bottom: 48px; }
    .index-header {
      max-width: 980px;
      margin: 0 auto;
      padding: 26px 16px 8px;
    }
    .index-header h1 { font-size: 24px; margin-bottom: 6px; }
    .index-search { margin-top: 12px; width: min(360px, 100%); }
    .index-section {
      max-width: 980px;
      margin: 16px auto;
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 16px;
      box-shadow: var(--shadow);
    }
    .conv-head { display: flex; align-items: center; gap: 12px; margin-bottom: 10px; }
    .conv-head .avatar { width: 42px; height: 42px; font-size: 17px; }
    .conv-meta h2 { font-size: 17px; margin-bottom: 2px; }
    .page-list { list-style: none; padding: 0; margin: 0; display: grid; gap: 6px; }
    .page-item a {
      display: flex;
      align-items: baseline;
      justify-content: space-between;
      gap: 12px;
      padding: 8px 10px;
      border-radius: 8px;
      border: 1px solid transparent;
      color: var(--text);
    }
    .page-item a:hover {
      background: color-mix(in srgb, var(--accent) 10%, transparent);
      border-color: color-mix(in srgb, var(--accent) 35%, transparent);
      text-decoration: none;
    }
    .page-no { color: var(--accent); font-weight: 600; white-space: nowrap; }
    .page-meta { color: var(--muted); font-size: 12px; text-align: right; }

    @media (max-width: 680px) {
      .chat-window { max-width: 100%; border-left-width: 1px; border-right-width: 1px; }
      .topbar-inner { padding: 8px 10px; gap: 8px; }
      .title-block h1 { font-size: 15px; }
      .search-input { width: 160px; }
      .messages { padding: 12px 10px 30px; }
      .msg { max-width: 90%; }
      .lightbox { padding: 48px 8px 40px; }
      .lightbox-nav { padding: 0 4px; }
    }
    @media print {
      .topbar, .chat-footer, .back-to-top, .search-input, .copy-btn, .pager, .lightbox { display: none !important; }
      body { background: #fff; }
      .chat-window { border: none; box-shadow: none; background: #fff; }
      .msg { break-inside: avoid; }
    }
    """#

    private static let script = #"""
    (function () {
      'use strict';

      // ---------- Lightbox ----------
      var lb = null, lbImg = null, lbCaption = null, lbCounter = null, lbIndex = 0, lbList = [];
      function ensureLightbox() {
        if (lb) return;
        lb = document.createElement('div');
        lb.id = 'fig-lightbox';
        lb.className = 'lightbox';
        lb.setAttribute('role', 'dialog');
        lb.setAttribute('aria-modal', 'true');
        lb.innerHTML =
          '<div class="lightbox-toolbar">' +
            '<button type="button" data-lb="zoom">缩放</button>' +
            '<button type="button" data-lb="close">关闭 ✕</button>' +
          '</div>' +
          '<div class="lightbox-nav">' +
            '<button type="button" data-lb="prev" aria-label="上一张">‹</button>' +
            '<button type="button" data-lb="next" aria-label="下一张">›</button>' +
          '</div>' +
          '<img alt="">' +
          '<div class="lightbox-caption"></div>';
        document.body.appendChild(lb);
        lbImg = lb.querySelector('img');
        lbCaption = lb.querySelector('.lightbox-caption');
        lbCounter = document.createElement('span');
        lb.addEventListener('click', function (e) {
          var action = e.target && e.target.getAttribute ? e.target.getAttribute('data-lb') : null;
          if (action === 'close') { closeLightbox(); return; }
          if (action === 'prev') { stepLightbox(-1); return; }
          if (action === 'next') { stepLightbox(1); return; }
          if (action === 'zoom') { lbImg.classList.toggle('zoomed'); return; }
          if (e.target === lb) closeLightbox();
        });
        lbImg.addEventListener('click', function (e) {
          e.stopPropagation();
          lbImg.classList.toggle('zoomed');
        });
      }
      function collectImages() {
        return Array.prototype.slice.call(document.querySelectorAll('.msg-image, .msg-sticker')).filter(function (el) {
          return el.getAttribute('src');
        });
      }
      function openLightbox(imgEl) {
        ensureLightbox();
        lbList = collectImages();
        lbIndex = lbList.indexOf(imgEl);
        if (lbIndex < 0) { lbList = [imgEl]; lbIndex = 0; }
        showLightbox();
        lb.classList.add('open');
        document.body.style.overflow = 'hidden';
      }
      function showLightbox() {
        var img = lbList[lbIndex];
        if (!img) return;
        lbImg.src = img.getAttribute('src');
        lbImg.classList.remove('zoomed');
        var alt = img.getAttribute('alt') || '图片';
        var msg = img.closest ? img.closest('.msg') : null;
        var sender = msg && msg.querySelector('.sender') ? msg.querySelector('.sender').textContent : '';
        var time = msg && msg.querySelector('time') ? msg.querySelector('time').textContent : '';
        lbCaption.textContent = alt + (sender ? ' · ' + sender : '') + (time ? ' · ' + time : '') + (lbList.length > 1 ? ' · ' + (lbIndex + 1) + ' / ' + lbList.length : '');
      }
      function stepLightbox(delta) {
        if (lbList.length < 2) return;
        lbIndex = (lbIndex + delta + lbList.length) % lbList.length;
        showLightbox();
      }
      function closeLightbox() {
        if (!lb) return;
        lb.classList.remove('open');
        lbImg.classList.remove('zoomed');
        document.body.style.overflow = '';
      }
      document.addEventListener('click', function (e) {
        var t = e.target;
        if (!t || !t.closest) return;
        var img = t.closest('.msg-image, .msg-sticker');
        if (img && !lb) { openLightbox(img); return; }
        if (img && lb && !lb.classList.contains('open')) { openLightbox(img); return; }
        var copyBtn = t.closest('.copy-btn');
        if (copyBtn) {
          var msg = copyBtn.closest('.msg');
          var bubble = msg ? msg.querySelector('.bubble') : null;
          if (!bubble) return;
          var text = bubble.innerText || bubble.textContent || '';
          var done = function () {
            var old = copyBtn.textContent;
            copyBtn.textContent = '已复制';
            setTimeout(function () { copyBtn.textContent = old; }, 1200);
          };
          if (navigator.clipboard && navigator.clipboard.writeText) {
            navigator.clipboard.writeText(text).then(done, function () { fallbackCopy(text, done); });
          } else {
            fallbackCopy(text, done);
          }
        }
      });
      function fallbackCopy(text, done) {
        var ta = document.createElement('textarea');
        ta.value = text;
        ta.style.position = 'fixed';
        ta.style.opacity = '0';
        document.body.appendChild(ta);
        ta.select();
        try { document.execCommand('copy'); done(); } catch (e) {}
        document.body.removeChild(ta);
      }
      document.addEventListener('keydown', function (e) {
        if (lb && lb.classList.contains('open')) {
          if (e.key === 'Escape') closeLightbox();
          else if (e.key === 'ArrowLeft') stepLightbox(-1);
          else if (e.key === 'ArrowRight') stepLightbox(1);
          else if (e.key === '+' || e.key === '=') lbImg.classList.add('zoomed');
          else if (e.key === '-') lbImg.classList.remove('zoomed');
          return;
        }
        if (e.key === '/' && !e.target.matches('input, textarea')) {
          var s = document.getElementById('msg-search') || document.getElementById('index-search');
          if (s) { e.preventDefault(); s.focus(); }
        }
      });

      // ---------- Current page search ----------
      var msgSearch = document.getElementById('msg-search');
      if (msgSearch) {
        var searchInfo = document.getElementById('search-info');
        var applyMsgSearch = function () {
          var q = msgSearch.value.trim().toLowerCase();
          var msgs = document.querySelectorAll('.messages .msg');
          var dividers = document.querySelectorAll('.messages .date-divider');
          var shown = 0;
          msgs.forEach(function (m) {
            if (!q) { m.classList.remove('hidden'); shown++; return; }
            var hit = (m.textContent || '').toLowerCase().indexOf(q) !== -1;
            m.classList.toggle('hidden', !hit);
            if (hit) shown++;
          });
          dividers.forEach(function (d) { d.classList.toggle('hidden', !!q); });
          if (searchInfo) {
            searchInfo.hidden = !q;
            searchInfo.textContent = q ? '本页匹配 ' + shown + ' 条消息' : '';
          }
        };
        msgSearch.addEventListener('input', applyMsgSearch);
      }

      // ---------- Index search ----------
      var idxSearch = document.getElementById('index-search');
      if (idxSearch) {
        var applyIndexSearch = function () {
          var q = idxSearch.value.trim().toLowerCase();
          var sections = document.querySelectorAll('.index-section');
          sections.forEach(function (sec) {
            var title = (sec.getAttribute('data-search') || '').toLowerCase();
            var items = sec.querySelectorAll('.page-item');
            var secMatched = !q || title.indexOf(q) !== -1;
            var any = false;
            items.forEach(function (li) {
              var text = (li.textContent || '').toLowerCase();
              var hit = !q || secMatched || text.indexOf(q) !== -1;
              li.classList.toggle('hidden', !hit);
              if (hit) any = true;
            });
            sec.classList.toggle('hidden', !!q && !any);
          });
        };
        idxSearch.addEventListener('input', applyIndexSearch);
      }

      // ---------- Back to top ----------
      var backBtn = document.getElementById('back-to-top');
      if (backBtn) {
        var onScroll = function () { backBtn.classList.toggle('visible', window.scrollY > 500); };
        window.addEventListener('scroll', onScroll, { passive: true });
        backBtn.addEventListener('click', function () { window.scrollTo({ top: 0, behavior: 'smooth' }); });
        onScroll();
      }
    })();
    """#
}
