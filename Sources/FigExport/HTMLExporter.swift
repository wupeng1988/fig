import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
import FigCore

public enum HTMLPageBreakMode: String, CaseIterable, Sendable {
    case messageCount = "count"
    case day
    case month

    public var displayName: String {
        switch self {
        case .messageCount: return "按消息条数"
        case .day: return "按天"
        case .month: return "按月"
        }
    }
}

public struct HTMLExportOptions: Sendable {
    /// 每页消息条数（按条数分页时是主要规则；按天/按月分页时作为单日/单月内最大条数）。
    public var messagesPerPage: Int
    /// 可选的单页字节上限（仅作为安全阈值；默认 nil 表示不做字节切分）。
    public var pageSizeLimitBytes: Int?
    /// true 时把图片/表情/视频封面内嵌为 data URI（单文件、体积更大）；默认 false 外置到 media/ 并按内容去重。
    public var embedImages: Bool
    public var includeMedia: Bool
    public var includeImages: Bool
    public var includeVoice: Bool
    public var includeVideos: Bool
    public var includeFiles: Bool
    /// true 时把 CSS/JS 内联进页面（便于单独拷贝单个 HTML；全导出搜索不可用）。
    public var inlineAssets: Bool
    public var pageBreakMode: HTMLPageBreakMode
    public var startTimestamp: Int64?
    public var endTimestamp: Int64?
    public var exportTitle: String?

    public init(
        messagesPerPage: Int = 100,
        pageSizeLimitBytes: Int? = nil,
        embedImages: Bool = false,
        includeMedia: Bool = true,
        includeImages: Bool = true,
        includeVoice: Bool = true,
        includeVideos: Bool = true,
        includeFiles: Bool = true,
        inlineAssets: Bool = false,
        pageBreakMode: HTMLPageBreakMode = .messageCount,
        startTimestamp: Int64? = nil,
        endTimestamp: Int64? = nil,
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
        self.includeImages = includeImages
        self.includeVoice = includeVoice
        self.includeVideos = includeVideos
        self.includeFiles = includeFiles
        self.inlineAssets = inlineAssets
        self.pageBreakMode = pageBreakMode
        self.startTimestamp = startTimestamp
        self.endTimestamp = endTimestamp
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
    public let firstPreview: String
    public let lastPreview: String
}

public struct HTMLExportResult: Equatable, Sendable {
    public let outputDirectory: URL
    public let indexPath: String
    public let pages: [ExportedPage]
    public let totalMessages: Int
    public let totalBytes: Int
    public let warnings: [String]
}

public final class HTMLExporter {
    private let store: ArchiveStore
    private let fileManager = FileManager.default

    public init(store: ArchiveStore) {
        self.store = store
    }

    private struct RenderedMessage {
        let html: String
        let copyText: String
        let sender: String
        let searchText: String
        let ocrText: String
        let preview: String
        let category: String
    }

    private struct RenderedItem {
        let message: StoredMessage
        let html: String
        let rendered: RenderedMessage
    }

    private struct WrittenPage {
        let pageIndex: Int
        let fileURL: URL
        let relativePath: String
        let messageCount: Int
        let firstTimestamp: Int64
        let lastTimestamp: Int64
        let firstPreview: String
        let lastPreview: String
    }

    private struct ImageAssetPaths {
        let display: String
        let thumb: String?
        let width: Int?
        let height: Int?
    }

    private struct EmbeddedImage {
        let mime: String
        let base64: String
        let width: Int?
        let height: Int?
    }

    private static let tokenNextLink = "__FIG_NEXT_LINK_4F2A__"
    private static let tokenTotalPages = "__FIG_TOTAL_PAGES_4F2A__"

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
        var searchManifestEntries: [[String: Any]] = []
        var totalMessages = 0
        var totalBytes = 0
        let totalCount = conversations.reduce(0) { $0 + ((try? store.messageCount(conversationID: $1.id)) ?? 0) }
        var processed = 0

        for conversation in conversations {
            let slug = Self.slug(for: conversation)
            let convDir = outputDirectory.appendingPathComponent("conv/\(slug)", isDirectory: true)
            try fm.createDirectory(at: convDir, withIntermediateDirectories: true)

            var pageBuffer: [RenderedItem] = []
            var pageBufferSize = Self.pageOverheadBytes
            var pagePeriod = ""
            var lastDayKey = ""
            var pageCounter = 0
            var writtenPages: [WrittenPage] = []
            var searchEntries: [[Any]] = []
            let maxMessages = max(1, options.messagesPerPage)

            func flushCurrentPage() throws {
                pageCounter += 1
                let relative = "conv/\(slug)/\(String(format: "part-%04d.html", pageCounter))"
                let written = try writePage(
                    conversation: conversation,
                    pageIndex: pageCounter,
                    items: pageBuffer,
                    convDir: convDir,
                    relativePath: relative,
                    rootPrefix: "../../",
                    inlineAssets: options.inlineAssets
                )
                writtenPages.append(written)
                for item in pageBuffer {
                    searchEntries.append([
                        item.message.id,
                        pageCounter,
                        item.rendered.searchText,
                        item.rendered.sender,
                        item.message.createTime,
                        item.message.category,
                        item.rendered.ocrText,
                    ])
                }
                pageBuffer.removeAll(keepingCapacity: true)
                pageBufferSize = Self.pageOverheadBytes
                pagePeriod = ""
            }

            // 分块流式读取消息，避免把超大单会话全部消息与附件一次载入内存
            var lastSortSeq: Int64?
            var lastLocalID: Int64 = 0
            let chunkSize = 500
            while true {
                let chunk = try store.messagesAscending(
                    conversationID: conversation.id,
                    afterSortSeq: lastSortSeq,
                    afterLocalID: lastLocalID,
                    limit: chunkSize
                )
                if chunk.isEmpty { break }
                for message in chunk {
                    lastSortSeq = message.sortSeq
                    lastLocalID = message.localId
                    if let start = options.startTimestamp, message.createTime > 0, message.createTime < start { continue }
                    if let end = options.endTimestamp, message.createTime > 0, message.createTime > end { continue }
                    totalMessages += 1
                    processed += 1
                    if processed % 50 == 0 {
                        progress(processed, max(totalCount, 1), "正在渲染：\(conversation.displayName)")
                    }
                    let rendered = try renderMessage(message, conversation: conversation, state: &state, rootPrefix: "../../")
                    let dayKey = Self.dayKey(message.createTime)
                    var html = rendered.html
                    if dayKey != lastDayKey {
                        html = Self.dateDividerHTML(message.createTime) + "\n" + html
                        lastDayKey = dayKey
                    }
                    let item = RenderedItem(message: message, html: html, rendered: rendered)
                    let itemSize = Data(html.utf8).count + 16
                    let periodKey = Self.periodKey(dayKey, mode: options.pageBreakMode)
                    let dateBoundary = options.pageBreakMode != .messageCount && !pageBuffer.isEmpty && periodKey != pagePeriod
                    let countReached = pageBuffer.count >= maxMessages
                    let sizeReached = options.pageSizeLimitBytes.map { pageBufferSize + itemSize > $0 } ?? false
                    if !pageBuffer.isEmpty && (countReached || sizeReached || dateBoundary) {
                        try flushCurrentPage()
                    }
                    if pageBuffer.isEmpty { pagePeriod = periodKey }
                    pageBuffer.append(item)
                    pageBufferSize += itemSize
                }
                if chunk.count < chunkSize { break }
            }
            if !pageBuffer.isEmpty {
                try flushCurrentPage()
            }
            if writtenPages.isEmpty {
                pageCounter = 1
                let relative = "conv/\(slug)/part-0001.html"
                let written = try writePage(
                    conversation: conversation,
                    pageIndex: 1,
                    items: [],
                    convDir: convDir,
                    relativePath: relative,
                    rootPrefix: "../../",
                    inlineAssets: options.inlineAssets
                )
                writtenPages.append(written)
            }

            // 回填下一页链接与总页数
            let totalPages = writtenPages.count
            var convPages: [ExportedPage] = []
            for written in writtenPages {
                var html = try String(contentsOf: written.fileURL, encoding: .utf8)
                let nextHref: String? = written.pageIndex < totalPages
                    ? String(format: "part-%04d.html", written.pageIndex + 1)
                    : nil
                let nextLink = nextHref.map { "<a class=\"pager-btn\" href=\"\($0)\">下一页 →</a>" }
                    ?? "<span class=\"pager-btn disabled\">下一页 →</span>"
                html = html.replacingOccurrences(of: Self.tokenNextLink, with: nextLink)
                    .replacingOccurrences(of: Self.tokenTotalPages, with: "\(totalPages)")
                let data = Data(html.utf8)
                try data.write(to: written.fileURL, options: .atomic)
                if let limit = options.pageSizeLimitBytes, data.count > limit {
                    state.warnings.append("页面 \(written.relativePath) 大小 \(data.count) 字节，超过单页上限 \(limit)（单条消息不拆分）")
                }
                totalBytes += data.count
                let page = ExportedPage(
                    conversationID: conversation.id,
                    conversationName: conversation.displayName,
                    relativePath: written.relativePath,
                    pageIndex: written.pageIndex,
                    messageCount: written.messageCount,
                    firstTimestamp: written.firstTimestamp,
                    lastTimestamp: written.lastTimestamp,
                    byteSize: data.count,
                    firstPreview: written.firstPreview,
                    lastPreview: written.lastPreview
                )
                convPages.append(page)
                pages.append(page)
            }

            // 全导出搜索索引分片（懒加载，file:// 下通过 <script> 注入）
            let shardObj: [String: Any] = [
                "name": conversation.displayName,
                "messages": searchEntries,
            ]
            let shardJS = "(window.__FIG_SEARCH_SHARDS=window.__FIG_SEARCH_SHARDS||{})[\(conversation.id)] = \(Self.jsJSON(shardObj));\n"
            try Data(shardJS.utf8).write(to: convDir.appendingPathComponent("search.js"), options: .atomic)
            searchManifestEntries.append([
                "id": conversation.id,
                "name": conversation.displayName,
                "dir": "conv/\(slug)",
                "shard": "conv/\(slug)/search.js",
                "count": searchEntries.count,
            ])

            let indexAvatar = avatarElement(
                username: conversation.username,
                displayName: conversation.displayName,
                sha: conversation.avatarSha256,
                rootPrefix: "",
                state: &state
            )
            indexSections.append(Self.indexSectionHTML(
                conversation: conversation,
                pages: convPages,
                avatarHTML: indexAvatar,
                rootPrefix: ""
            ))
            progress(processed, max(totalCount, 1), "已导出：\(conversation.displayName)")
        }

        let title = options.exportTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = (title?.isEmpty == false ? title! : "微信聊天记录导出")
        let searchManifestObj: [String: Any] = [
            "title": finalTitle,
            "generated_at": Int64(Date().timeIntervalSince1970),
            "conversations": searchManifestEntries,
        ]
        let searchManifestJS = "window.FIG_SEARCH_MANIFEST = \(Self.jsJSON(searchManifestObj));\n"
        try Data(searchManifestJS.utf8).write(
            to: outputDirectory.appendingPathComponent("assets/search-manifest.js"),
            options: .atomic
        )

        let indexHTML = Self.indexHTML(
            title: finalTitle,
            sections: indexSections,
            totalMessages: totalMessages,
            totalPages: pages.count,
            conversationCount: conversations.count,
            totalBytes: totalBytes,
            inlineAssets: options.inlineAssets
        )
        let indexURL = outputDirectory.appendingPathComponent("index.html")
        try Data(indexHTML.utf8).write(to: indexURL, options: .atomic)

        let manifest = Self.manifestJSON(
            conversations: conversations,
            pages: pages,
            totalMessages: totalMessages,
            totalBytes: totalBytes,
            options: options,
            title: finalTitle
        )
        try Data(manifest.utf8).write(to: outputDirectory.appendingPathComponent("manifest.json"), options: .atomic)

        return HTMLExportResult(
            outputDirectory: outputDirectory,
            indexPath: "index.html",
            pages: pages,
            totalMessages: totalMessages,
            totalBytes: totalBytes,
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
        var writtenMedia: Set<String> = []
        var imagePathCache: [String: ImageAssetPaths] = [:]
        var embeddedImageCache: [String: EmbeddedImage] = [:]
        var warnings: [String] = []
    }

    // MARK: - Message rendering

    private func renderMessage(_ message: StoredMessage, conversation: Conversation, state: inout ExportState, rootPrefix: String) throws -> RenderedMessage {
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
        let copyText = Self.copyText(for: message, payload: payload)
        let searchText = Self.searchIndexText(for: message, payload: payload)
        let ocrText = Self.ocrIndexText(for: message)
        let preview = Self.previewText(for: message, payload: payload)
        let ocrAttribute = ocrText.isEmpty ? "" : " data-ocr=\"\(Self.escapeAttributeMultiline(ocrText))\""
        let ocrTag = ocrText.isEmpty ? "" : "<span class=\"ocr-source-tag\" title=\"匹配文字来自图片 OCR 识别\">图片文字</span>"
        let html = """
        <article class="msg \(cls)" id="m-\(message.id)" data-mid="\(message.id)" data-cat="\(Self.escape(message.category))" data-copy="\(Self.escapeAttributeMultiline(copyText))"\(ocrAttribute)>
          \(avatarHTML)
          <div class="msg-content">
            <div class="meta"><span class="sender">\(Self.escape(sender))</span><time>\(Self.escape(time))</time>\(ocrTag)<button class="copy-btn" type="button" title="复制文本">复制</button></div>
            <div class="bubble">\(body)</div>
          </div>
        </article>
        """
        return RenderedMessage(
            html: html,
            copyText: copyText,
            sender: sender,
            searchText: searchText,
            ocrText: ocrText,
            preview: preview,
            category: message.category
        )
    }

    private static func copyText(for message: StoredMessage, payload: [String: Any]) -> String {
        switch message.category {
        case MessageCategory.text:
            return (payload["text"] as? String) ?? message.searchText
        case MessageCategory.image:
            return "[图片]"
        case MessageCategory.voice:
            if let att = message.attachments.first(where: { $0.kind == "voice" }), !att.transcription.isEmpty {
                return att.transcription
            }
            return "[语音]"
        case MessageCategory.video:
            return "[视频]"
        case MessageCategory.sticker:
            return "[动画表情]"
        case MessageCategory.file:
            if let att = message.attachments.first(where: { $0.kind == "file" }), !att.originalName.isEmpty {
                return att.originalName
            }
            return (payload["title"] as? String) ?? "文件"
        case MessageCategory.link:
            let parts = [
                payload["title"] as? String,
                payload["des"] as? String,
                payload["url"] as? String,
            ].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "链接" : parts.joined(separator: "\n")
        case MessageCategory.card:
            let parts = [
                payload["title"] as? String, payload["des"] as? String,
                payload["nickname"] as? String, payload["label"] as? String,
                payload["poiname"] as? String,
            ].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? "[卡片消息]" : parts.joined(separator: "\n")
        case MessageCategory.call:
            return "通话"
        case MessageCategory.revoke:
            return (payload["text"] as? String) ?? "撤回了一条消息"
        case MessageCategory.system:
            return (payload["text"] as? String) ?? message.searchText
        default:
            return (payload["raw_preview"] as? String) ?? "[未知消息类型 \(message.typeRaw)]"
        }
    }

    private static func searchIndexText(for message: StoredMessage, payload: [String: Any]) -> String {
        var parts: [String] = []
        func append(_ raw: String?) {
            guard let raw else { return }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !parts.contains(trimmed) else { return }
            parts.append(trimmed)
        }
        append(payload["text"] as? String)
        append(message.searchText)
        for attachment in message.attachments {
            append(attachment.transcription)
            append(attachment.ocrText)
            append(attachment.originalName)
        }
        return parts.joined(separator: " ").replacingOccurrences(of: "\n", with: " ")
    }

    /// 仅图片 OCR 识别文本（用于在搜索结果中标记“匹配来自图片”）。
    private static func ocrIndexText(for message: StoredMessage) -> String {
        var parts: [String] = []
        for attachment in message.attachments {
            let trimmed = attachment.ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !parts.contains(trimmed) else { continue }
            parts.append(trimmed)
        }
        return parts.joined(separator: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private static func previewText(for message: StoredMessage, payload: [String: Any]) -> String {
        let raw: String
        switch message.category {
        case MessageCategory.text:
            raw = (payload["text"] as? String) ?? message.searchText
        case MessageCategory.image:
            raw = "[图片]"
        case MessageCategory.voice:
            if let att = message.attachments.first(where: { $0.kind == "voice" }), !att.transcription.isEmpty {
                raw = att.transcription
            } else {
                raw = "[语音]"
            }
        case MessageCategory.video:
            raw = "[视频]"
        case MessageCategory.file:
            raw = message.attachments.first(where: { $0.kind == "file" })?.originalName.nonEmpty
                ?? (payload["title"] as? String)
                ?? "[文件]"
        case MessageCategory.sticker:
            raw = "[动画表情]"
        case MessageCategory.link:
            raw = (payload["title"] as? String) ?? "[链接]"
        case MessageCategory.card:
            raw = (payload["title"] as? String) ?? "[卡片消息]"
        case MessageCategory.call:
            raw = "[通话]"
        case MessageCategory.revoke:
            raw = (payload["text"] as? String) ?? "[撤回消息]"
        case MessageCategory.system:
            raw = (payload["text"] as? String) ?? message.searchText
        default:
            raw = (payload["raw_preview"] as? String) ?? "[未知消息类型 \(message.typeRaw)]"
        }
        let flat = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flat.count <= 72 { return flat }
        return String(flat.prefix(72)) + "…"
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
        guard state.options.includeMedia, state.options.includeImages else { return "<div class=\"missing\">[图片未导出]</div>" }
        guard let attachment = message.attachments.first(where: { $0.kind == "image" && ($0.status == "present" || $0.status == "thumb") && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[图片不可用]</div>"
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        let key = (attachment.sha256?.isEmpty == false ? attachment.sha256! : url.path) + ":image"
        // 缓存命中时不再读取/解码原图（同一图片在多条消息/多处出现时收益明显）
        if state.options.embedImages {
            if let cached = state.embeddedImageCache[key] {
                return embeddedImageHTML(
                    cached, alt: "图片", cssClass: "msg-image",
                    attachmentWidth: attachment.width, attachmentHeight: attachment.height
                )
            }
        } else if let paths = state.imagePathCache[key] {
            return externalImageHTML(
                paths, alt: "图片", cssClass: "msg-image",
                attachmentWidth: attachment.width, attachmentHeight: attachment.height,
                downloadable: true, rootPrefix: rootPrefix
            )
        }
        guard let data = try? Data(contentsOf: url) else {
            return "<div class=\"missing\">[图片不可用]</div>"
        }
        let detected = Self.sniffImageMime(data) ?? (attachment.mime.hasPrefix("image/") ? attachment.mime : "image/jpeg")
        return imageElement(
            data: data,
            mime: detected,
            cacheKey: key,
            preferredHash: attachment.sha256,
            alt: "图片",
            cssClass: "msg-image",
            attachmentWidth: attachment.width,
            attachmentHeight: attachment.height,
            downloadable: true,
            rootPrefix: rootPrefix,
            state: &state
        )
    }

    private func renderSticker(_ message: StoredMessage, state: inout ExportState, rootPrefix: String) -> String {
        guard state.options.includeMedia, state.options.includeImages else { return "<div class=\"missing\">[动画表情未导出]</div>" }
        guard let attachment = message.attachments.first(where: { $0.kind == "sticker" && ($0.status == "present" || $0.status == "thumb") && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[动画表情不可用]</div>"
        }
        let key = (attachment.sha256?.isEmpty == false ? attachment.sha256! : attachment.storedRelPath!) + ":sticker"
        if state.options.embedImages {
            if let cached = state.embeddedImageCache[key] {
                return embeddedImageHTML(
                    cached, alt: "动画表情", cssClass: "msg-sticker",
                    attachmentWidth: attachment.width, attachmentHeight: attachment.height
                )
            }
        } else if let paths = state.imagePathCache[key] {
            return externalImageHTML(
                paths, alt: "动画表情", cssClass: "msg-sticker",
                attachmentWidth: attachment.width, attachmentHeight: attachment.height,
                downloadable: true, rootPrefix: rootPrefix
            )
        }
        guard let data = try? Data(contentsOf: store.media.url(for: attachment.storedRelPath!)) else {
            return "<div class=\"missing\">[动画表情不可用]</div>"
        }
        let mime = Self.sniffImageMime(data) ?? (attachment.mime.isEmpty ? "image/gif" : attachment.mime)
        return imageElement(
            data: data,
            mime: mime,
            cacheKey: key,
            preferredHash: attachment.sha256,
            alt: "动画表情",
            cssClass: "msg-sticker",
            attachmentWidth: attachment.width,
            attachmentHeight: attachment.height,
            downloadable: true,
            rootPrefix: rootPrefix,
            state: &state
        )
    }

    private func imageElement(
        data: Data,
        mime: String,
        cacheKey: String,
        preferredHash: String?,
        alt: String,
        cssClass: String,
        attachmentWidth: Int?,
        attachmentHeight: Int?,
        downloadable: Bool,
        rootPrefix: String,
        state: inout ExportState
    ) -> String {
        if state.options.embedImages {
            let embedded: EmbeddedImage
            if let cached = state.embeddedImageCache[cacheKey] {
                embedded = cached
            } else {
                let prepared = Self.prepareImageSet(data: data, mime: mime)
                embedded = EmbeddedImage(
                    mime: prepared.displayMime,
                    base64: prepared.display.base64EncodedString(),
                    width: prepared.width,
                    height: prepared.height
                )
                state.embeddedImageCache[cacheKey] = embedded
            }
            return embeddedImageHTML(
                embedded, alt: alt, cssClass: cssClass,
                attachmentWidth: attachmentWidth, attachmentHeight: attachmentHeight
            )
        }

        let paths: ImageAssetPaths
        if let cached = state.imagePathCache[cacheKey] {
            paths = cached
        } else {
            let prepared = Self.prepareImageSet(data: data, mime: mime)
            let hash = Self.mediaHash(preferred: preferredHash, data: prepared.display)
            let displayName = "\(hash).\(Self.fileExtension(forMime: prepared.displayMime))"
            guard let displayRel = writeMediaFile(prepared.display, name: displayName, state: &state) else {
                return "<div class=\"missing\">[图片导出失败]</div>"
            }
            var thumbRel: String? = nil
            if let thumbData = prepared.thumb, let thumbMime = prepared.thumbMime {
                let thumbName = "\(hash)-thumb.\(Self.fileExtension(forMime: thumbMime))"
                thumbRel = writeMediaFile(thumbData, name: thumbName, state: &state)
            }
            paths = ImageAssetPaths(
                display: displayRel,
                thumb: thumbRel,
                width: prepared.width,
                height: prepared.height
            )
            state.imagePathCache[cacheKey] = paths
        }
        return externalImageHTML(
            paths, alt: alt, cssClass: cssClass,
            attachmentWidth: attachmentWidth, attachmentHeight: attachmentHeight,
            downloadable: downloadable, rootPrefix: rootPrefix
        )
    }

    private func embeddedImageHTML(
        _ embedded: EmbeddedImage,
        alt: String,
        cssClass: String,
        attachmentWidth: Int?,
        attachmentHeight: Int?
    ) -> String {
        var attrs = ""
        if let w = attachmentWidth ?? embedded.width, let h = attachmentHeight ?? embedded.height, w > 0, h > 0 {
            attrs = " width=\"\(w)\" height=\"\(h)\""
        }
        return "<img loading=\"lazy\" class=\"\(cssClass)\" alt=\"\(Self.escape(alt))\" src=\"data:\(embedded.mime);base64,\(embedded.base64)\"\(attrs)>"
    }

    private func externalImageHTML(
        _ paths: ImageAssetPaths,
        alt: String,
        cssClass: String,
        attachmentWidth: Int?,
        attachmentHeight: Int?,
        downloadable: Bool,
        rootPrefix: String
    ) -> String {
        let src = rootPrefix + (paths.thumb ?? paths.display)
        var extra = ""
        if paths.thumb != nil {
            extra += " data-full=\"\(rootPrefix)\(paths.display)\""
            if downloadable { extra += " data-download=\"\(rootPrefix)\(paths.display)\"" }
        } else if downloadable {
            extra += " data-download=\"\(rootPrefix)\(paths.display)\""
        }
        var sizeAttrs = ""
        if let w = attachmentWidth ?? paths.width, let h = attachmentHeight ?? paths.height, w > 0, h > 0 {
            sizeAttrs = " width=\"\(w)\" height=\"\(h)\""
        }
        return "<img loading=\"lazy\" class=\"\(cssClass)\" alt=\"\(Self.escape(alt))\" src=\"\(src)\"\(extra)\(sizeAttrs)>"
    }

    private func writeMediaFile(_ data: Data, name: String, state: inout ExportState) -> String? {
        let safeName = Self.sanitizeFileName(name)
        let rel = "media/\(safeName)"
        if state.writtenMedia.contains(rel) {
            let dest = state.outputDirectory.appendingPathComponent(rel)
            if fileManager.fileExists(atPath: dest.path) { return rel }
        }
        let dest = state.outputDirectory.appendingPathComponent(rel)
        do {
            try fileManager.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest, options: .atomic)
            state.writtenMedia.insert(rel)
            return rel
        } catch {
            state.warnings.append("写入媒体失败：\(rel)：\(error.localizedDescription)")
            return nil
        }
    }

    private func renderVoice(_ message: StoredMessage, payload: [String: Any], state: inout ExportState, rootPrefix: String) -> String {
        guard let attachment = message.attachments.first(where: { $0.kind == "voice" && $0.status == "present" && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[语音不可用]</div>"
        }
        var parts: [String] = []
        if !attachment.transcription.isEmpty {
            parts.append("<div class=\"transcript\">\(Self.escape(attachment.transcription))</div>")
        }
        guard state.options.includeMedia, state.options.includeVoice else {
            parts.append("<div class=\"missing\">[语音文件未导出]</div>")
            return parts.joined(separator: "\n")
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        if let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: "voice.\(url.pathExtension)", folder: "media", state: &state) {
            var duration = ""
            if let ms = attachment.durationMs, ms > 0 {
                duration = "<span class=\"voice-duration\">\(max(1, ms / 1000))″</span>"
            }
            parts.append("<div class=\"voice-row\">\(duration)<audio controls preload=\"metadata\" src=\"\(rootPrefix)\(copied)\"></audio></div>")
            parts.append("<div class=\"media-actions\"><a href=\"\(rootPrefix)\(copied)\" download>下载语音</a></div>")
        } else {
            parts.append("<div class=\"missing\">[语音文件未包含]</div>")
        }
        return parts.joined(separator: "\n")
    }

    private func renderVideo(_ message: StoredMessage, state: inout ExportState, rootPrefix: String) -> String {
        guard state.options.includeMedia, state.options.includeVideos else {
            return "<div class=\"missing\">[视频未导出]</div>"
        }
        guard let attachment = message.attachments.first(where: { $0.kind == "video" && $0.status == "present" && $0.storedRelPath != nil }) else {
            return "<div class=\"missing\">[视频不可用]</div>"
        }
        let url = store.media.url(for: attachment.storedRelPath!)
        if let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: "video.\(url.pathExtension)", folder: "media", state: &state) {
            var poster = ""
            if let thumb = message.attachments.first(where: { $0.role == "thumb" && $0.status == "present" && $0.storedRelPath != nil }),
               let data = try? Data(contentsOf: store.media.url(for: thumb.storedRelPath!)) {
                let mime = Self.sniffImageMime(data) ?? (thumb.mime.isEmpty ? "image/jpeg" : thumb.mime)
                if state.options.embedImages {
                    let prepared = Self.prepareImageForHTML(data: data, mime: mime)
                    poster = " poster=\"data:\(prepared.mime);base64,\(prepared.data.base64EncodedString())\""
                } else if let posterRel = writeMediaFile(data, name: "\(Self.mediaHash(preferred: thumb.sha256, data: data))-poster.\(Self.fileExtension(forMime: mime))", state: &state) {
                    poster = " poster=\"\(rootPrefix)\(posterRel)\""
                }
            }
            var meta: [String] = []
            if let ms = attachment.durationMs, ms > 0 { meta.append("时长约 \(max(1, ms / 1000)) 秒") }
            if attachment.size > 0 { meta.append(Self.formatBytes(attachment.size)) }
            let metaHTML = meta.isEmpty ? "" : " <span class=\"muted\">(\(meta.joined(separator: " · ")))</span>"
            return """
            <video controls preload="metadata"\(poster) src="\(rootPrefix)\(copied)"></video>
            <div class="media-actions"><a href="\(rootPrefix)\(copied)" download>下载视频</a>\(metaHTML)</div>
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
        let name = attachment.originalName.isEmpty ? fallbackName : attachment.originalName
        guard state.options.includeMedia, state.options.includeFiles else {
            return "<div class=\"file-card missing\">📄 \(Self.escape(name)) <span class=\"muted\">[文件未导出]</span></div>"
        }
        let url = store.media.url(for: rel)
        if let copied = try? copyToExport(url: url, sha: attachment.sha256, originalName: name, folder: "files", state: &state) {
            let sizeText = attachment.size > 0 ? " <span class=\"muted\">(\(Self.formatBytes(attachment.size)))</span>" : ""
            let ext = (name as NSString).pathExtension.uppercased()
            let badge = ext.isEmpty ? "📄" : "📄 <span class=\"file-badge\">\(Self.escape(ext))</span>"
            return "<div class=\"file-card\">\(badge) <a href=\"\(rootPrefix)\(copied)\" target=\"_blank\" rel=\"noopener noreferrer\">\(Self.escape(name))</a>\(sizeText) <span class=\"file-actions\"><a href=\"\(rootPrefix)\(copied)\" download>下载</a></span></div>"
        }
        return "<div class=\"file-card missing\">📄 \(Self.escape(name)) <span class=\"muted\">[文件导出失败]</span></div>"
    }

    private func renderLink(_ payload: [String: Any]) -> String {
        let title = Self.escape((payload["title"] as? String) ?? "链接")
        let des = Self.escape((payload["des"] as? String) ?? "")
        let url = (payload["url"] as? String) ?? ""
        var html = "<div class=\"link-card\"><div class=\"link-title\">\(title)</div>"
        if !des.isEmpty { html += "<div class=\"link-desc\">\(des)</div>" }
        if let safe = Self.safeURL(url) {
            html += "<div><a href=\"\(Self.escape(safe))\" target=\"_blank\" rel=\"noopener noreferrer\">\(Self.escape(safe))</a></div>"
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

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func dayKey(_ ts: Int64) -> String {
        guard ts > 0 else { return "" }
        return dayKeyFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    private static func periodKey(_ dayKey: String, mode: HTMLPageBreakMode) -> String {
        switch mode {
        case .messageCount, .day: return dayKey
        case .month: return String(dayKey.prefix(7))
        }
    }

    static func dateDividerHTML(_ ts: Int64) -> String {
        let label = ts > 0 ? dayLabelFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts))) : ""
        return "<div class=\"date-divider\"><span>\(escape(label))</span></div>"
    }

    private static func shortDayLabel(_ ts: Int64) -> String {
        guard ts > 0 else { return "" }
        return shortDayFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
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

    private struct PreparedImageSet {
        let display: Data
        let displayMime: String
        let thumb: Data?
        let thumbMime: String?
        let width: Int?
        let height: Int?
    }

    private static func thumbnailImage(_ source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func bestEncodedImage(_ image: CGImage, quality: Double, preferPNG: Bool) -> (Data, String)? {
        let jpeg = encodeImage(image, type: UTType.jpeg.identifier as CFString, quality: quality)
        let png = encodeImage(image, type: UTType.png.identifier as CFString)
        switch (jpeg, png) {
        case let (j?, p?):
            if preferPNG {
                return p.count <= Int(Double(j.count) * 1.35) ? (p, "image/png") : (j, "image/jpeg")
            }
            return j.count <= p.count ? (j, "image/jpeg") : (p, "image/png")
        case let (j?, nil):
            return (j, "image/jpeg")
        case let (nil, p?):
            return (p, "image/png")
        default:
            return nil
        }
    }

    /// 生成外置媒体使用的展示图与缩略图；GIF 或无法解码的图片保持原样。
    private static func prepareImageSet(data: Data, mime: String) -> PreparedImageSet {
        if mime == "image/gif" {
            return PreparedImageSet(display: data, displayMime: mime, thumb: nil, thumbMime: nil, width: nil, height: nil)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return PreparedImageSet(display: data, displayMime: mime, thumb: nil, thumbMime: nil, width: nil, height: nil)
        }
        var width = 0
        var height = 0
        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        }
        let maxDim = max(width, height)
        let preferPNG = mime == "image/png"
        var displayData = data
        var displayMime = mime

        if data.count >= 250_000 || maxDim > 1600 {
            if let resized = thumbnailImage(source, maxPixel: 1600),
               let encoded = bestEncodedImage(resized, quality: 0.82, preferPNG: preferPNG),
               encoded.0.count < data.count {
                displayData = encoded.0
                displayMime = encoded.1
            }
        }

        var thumbData: Data? = nil
        var thumbMime: String? = nil
        if maxDim > 520 || data.count > 180_000 {
            if let thumbImage = thumbnailImage(source, maxPixel: 480),
               let encoded = bestEncodedImage(thumbImage, quality: 0.78, preferPNG: false),
               encoded.0.count < displayData.count {
                thumbData = encoded.0
                thumbMime = encoded.1
            }
        }
        return PreparedImageSet(
            display: displayData,
            displayMime: displayMime,
            thumb: thumbData,
            thumbMime: thumbMime,
            width: width > 0 ? width : nil,
            height: height > 0 ? height : nil
        )
    }

    /// 兼容旧接口：缩放/压缩内嵌图片，避免单页 HTML 因原图 base64 变得过大；GIF/小图保持原样。
    static func prepareImageForHTML(data: Data, mime: String) -> (data: Data, mime: String) {
        let prepared = prepareImageSet(data: data, mime: mime)
        return (prepared.display, prepared.displayMime)
    }

    private static func mediaHash(preferred: String?, data: Data) -> String {
        if let preferred, !preferred.isEmpty {
            let cleaned = preferred.lowercased().filter { $0.isHexDigit }
            if cleaned.count >= 16 { return String(cleaned.prefix(64)) }
        }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func fileExtension(forMime mime: String) -> String {
        switch mime.lowercased() {
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/jpeg", "image/jpg": return "jpg"
        default: return "bin"
        }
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
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: url, to: destination)
        state.fileNamesUsed.insert(candidate.lowercased())
        let rel = "\(folder)/\(candidate)"
        state.copiedFiles[key] = rel
        return rel
    }

    // MARK: - Page writing

    private static let pageOverheadBytes = 4800

    private func writePage(
        conversation: Conversation,
        pageIndex: Int,
        items: [RenderedItem],
        convDir: URL,
        relativePath: String,
        rootPrefix: String,
        inlineAssets: Bool
    ) throws -> WrittenPage {
        let fileName = String(format: "part-%04d.html", pageIndex)
        let prevHref: String? = pageIndex > 1 ? String(format: "part-%04d.html", pageIndex - 1) : nil
        let html = Self.pageHTML(
            conversation: conversation,
            messages: items.map(\.message),
            renderedMessages: items.map(\.html),
            pageIndex: pageIndex,
            prevHref: prevHref,
            nextLinkToken: Self.tokenNextLink,
            totalPagesToken: Self.tokenTotalPages,
            relativePath: relativePath,
            rootPrefix: rootPrefix,
            inlineAssets: inlineAssets
        )
        let fileURL = convDir.appendingPathComponent(fileName)
        try Data(html.utf8).write(to: fileURL, options: .atomic)
        return WrittenPage(
            pageIndex: pageIndex,
            fileURL: fileURL,
            relativePath: relativePath,
            messageCount: items.count,
            firstTimestamp: items.first?.message.createTime ?? 0,
            lastTimestamp: items.last?.message.createTime ?? 0,
            firstPreview: items.first?.rendered.preview ?? "",
            lastPreview: items.last?.rendered.preview ?? ""
        )
    }

    // MARK: - Templates

    private static func pageHTML(
        conversation: Conversation,
        messages: [StoredMessage],
        renderedMessages: [String],
        pageIndex: Int,
        prevHref: String?,
        nextLinkToken: String,
        totalPagesToken: String,
        relativePath: String,
        rootPrefix: String,
        inlineAssets: Bool
    ) -> String {
        let firstTime = messages.first.map { formatTime($0.createTime) } ?? ""
        let lastTime = messages.last.map { formatTime($0.createTime) } ?? ""
        let prevLink = prevHref.map { "<a class=\"pager-btn\" href=\"\($0)\">← 上一页</a>" } ?? "<span class=\"pager-btn disabled\">← 上一页</span>"
        let rangeText = firstTime.isEmpty ? "" : "\(firstTime) ~ \(lastTime)"
        let styleTag = inlineAssets ? "<style>\n\(stylesheet)\n</style>" : "<link rel=\"stylesheet\" href=\"\(rootPrefix)assets/style.css\">"
        let scriptTags = inlineAssets
            ? "<script>\n\(script)\n</script>"
            : "<script src=\"\(rootPrefix)assets/search-manifest.js\"></script>\n<script src=\"\(rootPrefix)assets/app.js\"></script>"
        let csp = inlineAssets
            ? "default-src 'none'; img-src 'self' data: file: blob:; media-src 'self' data: file: blob:; style-src 'self' 'unsafe-inline' file:; script-src 'self' 'unsafe-inline' file:; font-src 'self' file:; base-uri 'none'; form-action 'none'"
            : "default-src 'none'; img-src 'self' data: file: blob:; media-src 'self' data: file: blob:; style-src 'self' 'unsafe-inline' file:; script-src 'self' file:; font-src 'self' file:; base-uri 'none'; form-action 'none'"
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <title>\(escape(conversation.displayName)) - 第 \(pageIndex) 页</title>
        \(styleTag)
        </head>
        <body class="chat-page" data-root="\(rootPrefix)" data-context="chat" data-rel="\(escape(relativePath))" data-conv-id="\(conversation.id)" data-page-index="\(pageIndex)">
        <div class="chat-window">
        <header class="topbar">
          <div class="topbar-inner">
            <a class="index-link" href="\(rootPrefix)index.html">← 返回索引</a>
            <div class="title-block">
              <h1>\(escape(conversation.displayName))</h1>
              <div class="sub">第 \(pageIndex) / \(totalPagesToken) 页 · 本页 \(messages.count) 条 · \(escape(rangeText))</div>
            </div>
            <div class="top-tools">
              <input id="msg-search" class="search-input" type="search" placeholder="搜索本页 / 全部导出…" aria-label="搜索消息">
              <div class="pager">\(prevLink)<span class="pager-page">\(pageIndex) / \(totalPagesToken)</span>\(nextLinkToken)</div>
            </div>
          </div>
        </header>
        <div id="search-info" class="search-info" hidden></div>
        <main class="messages" id="messages">
        \(renderedMessages.joined(separator: "\n"))
        </main>
        <footer class="chat-footer">
          <span class="sub">本页 \(messages.count) 条消息 · \(escape(rangeText))</span>
          <nav class="pager">\(prevLink)<a class="pager-btn" href="\(rootPrefix)index.html">索引</a>\(nextLinkToken)</nav>
        </footer>
        </div>
        <button id="back-to-top" class="back-to-top" type="button" title="回到顶部" aria-label="回到顶部">↑</button>
        \(scriptTags)
        </body>
        </html>
        """
    }

    private static func indexSectionHTML(conversation: Conversation, pages: [ExportedPage], avatarHTML: String, rootPrefix: String) -> String {
        var items = ""
        var seenDays = Set<String>()
        var jumpChips = ""
        for page in pages {
            let range = page.firstTimestamp > 0 ? "\(formatTime(page.firstTimestamp)) ~ \(formatTime(page.lastTimestamp))" : ""
            let previewParts = [page.firstPreview, page.lastPreview]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            var previewHTML = ""
            if let first = previewParts.first {
                previewHTML = "<div class=\"page-preview\">\(escape(first))\(previewParts.count > 1 && previewParts.last != first ? " … " + escape(previewParts.last!) : "")</div>"
            }
            items += """
            <li class="page-item" data-search="\(escape("第 \(page.pageIndex) 页 \(range) \(page.messageCount) 条 \(previewParts.joined(separator: " "))"))"><a href="\(rootPrefix)\(page.relativePath)">
              <div class="page-row">
                <span class="page-no">第 \(page.pageIndex) 页</span>
                <span class="page-meta">\(page.messageCount) 条\(range.isEmpty ? "" : " · \(escape(range))") · \(formatBytes(Int64(page.byteSize)))</span>
              </div>
              \(previewHTML)
            </a></li>

            """
            if page.firstTimestamp > 0 {
                let dayKey = dayKey(page.firstTimestamp)
                if seenDays.insert(dayKey).inserted {
                    let label = shortDayLabel(page.firstTimestamp)
                    jumpChips += "<a class=\"date-chip\" href=\"\(rootPrefix)\(page.relativePath)\">\(escape(label))</a>"
                }
            }
        }
        let total = pages.reduce(0) { $0 + $1.messageCount }
        let jumpHTML = jumpChips.isEmpty ? "" : "<div class=\"date-jump\"><span class=\"date-jump-label\">按日期跳转：</span>\(jumpChips)</div>"
        return """
        <section class="index-section" data-search="\(escape(conversation.displayName + " " + conversation.username + " " + conversation.kind))">
          <div class="conv-head">
            \(avatarHTML)
            <div class="conv-meta">
              <h2>\(escape(conversation.displayName))</h2>
              <div class="sub">\(escape(conversation.username)) · 共 \(total) 条消息 · \(pages.count) 个页面</div>
            </div>
          </div>
          \(jumpHTML)
          <ol class="page-list">
        \(items)
          </ol>
        </section>
        """
    }

    private static func indexHTML(title: String, sections: [String], totalMessages: Int, totalPages: Int, conversationCount: Int, totalBytes: Int, inlineAssets: Bool) -> String {
        let styleTag = inlineAssets ? "<style>\n\(stylesheet)\n</style>" : "<link rel=\"stylesheet\" href=\"assets/style.css\">"
        let scriptTags = inlineAssets
            ? "<script>\n\(script)\n</script>"
            : "<script src=\"assets/search-manifest.js\"></script>\n<script src=\"assets/app.js\"></script>"
        let csp = inlineAssets
            ? "default-src 'none'; img-src 'self' data: file: blob:; media-src 'self' data: file: blob:; style-src 'self' 'unsafe-inline' file:; script-src 'self' 'unsafe-inline' file:; font-src 'self' file:; base-uri 'none'; form-action 'none'"
            : "default-src 'none'; img-src 'self' data: file: blob:; media-src 'self' data: file: blob:; style-src 'self' 'unsafe-inline' file:; script-src 'self' file:; font-src 'self' file:; base-uri 'none'; form-action 'none'"
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <title>\(escape(title))</title>
        \(styleTag)
        </head>
        <body class="index-page" data-root="" data-context="index">
        <header class="index-header">
          <h1>\(escape(title))</h1>
          <div class="sub">共 \(conversationCount) 个会话 · \(totalMessages) 条消息 · \(totalPages) 个页面 · 总大小 \(formatBytes(Int64(totalBytes))) · 导出时间 \(escape(formatTime(Int64(Date().timeIntervalSince1970))))</div>
          <input id="index-search" class="search-input index-search" type="search" placeholder="搜索会话、页面或全部消息…" aria-label="搜索会话、页面或全部消息">
        </header>
        <main id="index-main">
        \(sections.joined(separator: "\n"))
        </main>
        \(scriptTags)
        </body>
        </html>
        """
    }

    private static func manifestJSON(
        conversations: [Conversation],
        pages: [ExportedPage],
        totalMessages: Int,
        totalBytes: Int,
        options: HTMLExportOptions,
        title: String
    ) -> String {
        let grouped = Dictionary(grouping: pages, by: { $0.conversationID })
        let convList: [[String: Any]] = conversations.map { conv in
            let convPages = grouped[conv.id] ?? []
            return [
                "id": conv.id,
                "username": conv.username,
                "name": conv.displayName,
                "kind": conv.kind,
                "message_count": convPages.reduce(0) { $0 + $1.messageCount },
                "pages": convPages.count,
                "first_timestamp": convPages.first?.firstTimestamp ?? 0,
                "last_timestamp": convPages.last?.lastTimestamp ?? 0,
            ]
        }
        let obj: [String: Any] = [
            "version": 2,
            "generated_at": Int64(Date().timeIntervalSince1970),
            "title": title,
            "total_conversations": conversations.count,
            "total_messages": totalMessages,
            "total_pages": pages.count,
            "total_bytes": totalBytes,
            "search_index": "assets/search-manifest.js",
            "options": [
                "messages_per_page": options.messagesPerPage,
                "page_break_mode": options.pageBreakMode.rawValue,
                "embed_images": options.embedImages,
                "include_media": options.includeMedia,
                "include_images": options.includeImages,
                "include_voice": options.includeVoice,
                "include_videos": options.includeVideos,
                "include_files": options.includeFiles,
                "inline_assets": options.inlineAssets,
                "start_timestamp": options.startTimestamp as Any? ?? NSNull(),
                "end_timestamp": options.endTimestamp as Any? ?? NSNull(),
            ] as [String: Any],
            "conversations": convList,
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
                    "first_preview": p.firstPreview,
                    "last_preview": p.lastPreview,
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

    private static func escapeAttributeMultiline(_ string: String) -> String {
        escape(string)
            .replacingOccurrences(of: "\r\n", with: "&#10;")
            .replacingOccurrences(of: "\n", with: "&#10;")
            .replacingOccurrences(of: "\r", with: "&#10;")
    }

    private static func jsJSON(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]),
              var string = String(data: data, encoding: .utf8) else { return "null" }
        // 避免旧式 JS 解析器把 U+2028/U+2029 当换行；外部 .js 也一并转义更稳妥。
        string = string
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return string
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
        return timeFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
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
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

extension HTMLExporter {
    fileprivate static let stylesheet = #"""
    :root {
      color-scheme: light dark;
      --bg: #ececec;
      --panel: #ffffff;
      --card: #ffffff;
      --in: #f2f2f2;
      --in-text: #1f2328;
      --text: #1f2328;
      --muted: #6b7280;
      --border: #e3e5e8;
      --accent: #07c160;
      --accent-strong: #06ad56;
      --out: #95ec69;
      --out-text: #15230f;
      --out-link: #0b5f32;
      --shadow: 0 1px 3px rgba(0, 0, 0, 0.08);
      --chat-bg: #f8f8f8;
      --chat-border: #e4e6e9;
      --page-bg: #ededed;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #111315;
        --panel: #1a1d21;
        --card: #20242a;
        --in: #252b33;
        --in-text: #e8eaed;
        --text: #e8eaed;
        --muted: #9aa3ad;
        --border: #2c323a;
        --accent: #2ee07a;
        --accent-strong: #23c968;
        --out: #2a6b47;
        --out-text: #eafff1;
        --out-link: #b9ffd4;
        --shadow: 0 1px 4px rgba(0, 0, 0, 0.35);
        --chat-bg: #1c2026;
        --chat-border: #343b44;
        --page-bg: #101214;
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
    mark { background: #ffe58a; color: #1f2328; border-radius: 2px; padding: 0 1px; }

    /* chat window frame (模拟微信聊天历史窗口的左右边框) */
    .chat-page {
      background: var(--page-bg);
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
      width: 230px;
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
      position: relative;
      z-index: 0;
      display: flex;
      flex-direction: row;
      align-items: flex-start;
      gap: 9px;
      max-width: 78%;
      align-self: flex-start;
      animation: msg-in 0.18s ease-out;
      scroll-margin-top: 90px;
    }
    .msg::before {
      content: "";
      position: absolute;
      inset: -4px -6px;
      border-radius: 12px;
      background-color: transparent;
      pointer-events: none;
      z-index: -1;
    }
    @keyframes msg-in { from { opacity: 0; transform: translateY(3px); } to { opacity: 1; transform: none; } }
    .msg.outgoing { align-self: flex-end; flex-direction: row-reverse; }
    .msg.system { align-self: center; max-width: 92%; }
    /* 从搜索结果跳转定位到某条消息时，整条记录背景闪烁 3 次提示匹配位置 */
    .msg.hash-target::before {
      animation: hash-flash 2.1s ease-in-out;
    }
    @keyframes hash-flash {
      0%, 100% { background-color: transparent; }
      10%, 38%, 65% { background-color: color-mix(in srgb, var(--accent) 32%, transparent); }
      24%, 52%, 82% { background-color: transparent; }
    }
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
    .msg:hover .copy-btn, .copy-btn:focus-visible { opacity: 1; }
    .copy-btn:hover { background: var(--border); color: var(--text); }
    @media (hover: none) { .copy-btn { opacity: 1; } }
    .bubble {
      background: var(--in);
      color: var(--in-text);
      border-radius: 12px;
      padding: 9px 12px;
      max-width: 100%;
      box-shadow: var(--shadow);
      word-break: break-word;
      overflow-wrap: anywhere;
      white-space: normal;
    }
    .msg.outgoing .bubble { background: var(--out); color: var(--out-text); }
    .msg.outgoing .bubble a { color: var(--out-link); }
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
    .voice-row { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
    .voice-duration { font-size: 12px; color: var(--muted); }
    .media-actions { margin-top: 5px; font-size: 12px; display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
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
      background: var(--in);
      max-width: 420px;
    }
    .msg.outgoing .file-card, .msg.outgoing .link-card, .msg.outgoing .card {
      background: color-mix(in srgb, var(--out) 82%, #fff 18%);
    }
    .file-card a { font-weight: 600; }
    .file-badge {
      display: inline-block;
      font-size: 10px;
      font-weight: 700;
      padding: 0 4px;
      border-radius: 4px;
      background: var(--border);
      color: var(--muted);
      vertical-align: 1px;
    }
    .file-actions { margin-left: 4px; font-size: 12px; white-space: nowrap; }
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
      overflow: hidden;
    }
    .lightbox.open { display: flex; }
    .lightbox img {
      max-width: none;
      max-height: none;
      border-radius: 6px;
      box-shadow: 0 12px 50px rgba(0, 0, 0, 0.55);
      cursor: zoom-in;
      user-select: none;
      touch-action: none;
      will-change: transform;
      transform-origin: center center;
    }
    .lightbox img.zoomed { cursor: grab; }
    .lightbox img.dragging { cursor: grabbing; }
    .lightbox-toolbar {
      position: absolute;
      top: 14px;
      right: 18px;
      display: flex;
      gap: 8px;
      flex-wrap: wrap;
      justify-content: flex-end;
      z-index: 2;
    }
    .lightbox-toolbar button, .lightbox-toolbar a, .lightbox-nav button {
      border: 0;
      border-radius: 8px;
      background: rgba(255, 255, 255, 0.16);
      color: #fff;
      padding: 6px 12px;
      cursor: pointer;
      font-size: 13px;
      text-decoration: none;
      line-height: 1.4;
    }
    .lightbox-toolbar button:hover, .lightbox-toolbar a:hover, .lightbox-nav button:hover { background: rgba(255, 255, 255, 0.28); text-decoration: none; }
    .lightbox-toolbar button:disabled, .lightbox-nav button:disabled { opacity: 0.35; cursor: default; }
    .lightbox-toolbar button:disabled:hover, .lightbox-nav button:disabled:hover { background: rgba(255, 255, 255, 0.16); }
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
      pointer-events: none;
    }

    /* global search panel */
    .global-search-panel {
      position: fixed;
      top: 66px;
      left: 50%;
      transform: translateX(-50%);
      width: min(760px, calc(100vw - 24px));
      max-height: min(68vh, 620px);
      display: flex;
      flex-direction: column;
      background: var(--panel);
      color: var(--text);
      border: 1px solid var(--border);
      border-radius: 14px;
      box-shadow: 0 18px 60px rgba(0, 0, 0, 0.28);
      z-index: 200;
      overflow: hidden;
    }
    .global-search-panel[hidden] { display: none; }
    .gsp-header {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      padding: 10px 14px;
      border-bottom: 1px solid var(--border);
      background: color-mix(in srgb, var(--panel) 92%, var(--bg));
      font-size: 12px;
      color: var(--muted);
    }
    .gsp-close {
      border: 1px solid var(--border);
      background: var(--card);
      color: var(--text);
      border-radius: 8px;
      padding: 3px 10px;
      cursor: pointer;
      font-size: 12px;
    }
    .gsp-results { overflow: auto; padding: 6px; }
    .gsp-item {
      display: block;
      padding: 8px 10px;
      border-radius: 9px;
      color: var(--text);
      border: 1px solid transparent;
    }
    .gsp-item:hover {
      background: color-mix(in srgb, var(--accent) 9%, transparent);
      border-color: color-mix(in srgb, var(--accent) 30%, transparent);
      text-decoration: none;
    }
    .gsp-item-head { display: flex; align-items: baseline; gap: 8px; flex-wrap: wrap; }
    .gsp-conv { font-weight: 600; font-size: 13px; color: var(--text); }
    .gsp-meta { color: var(--muted); font-size: 11px; }
    .gsp-snippet { margin-top: 3px; color: var(--muted); font-size: 12px; line-height: 1.5; word-break: break-word; }
    .gsp-ocr-badge {
      display: inline-flex;
      align-items: center;
      padding: 1px 6px;
      border-radius: 999px;
      background: color-mix(in srgb, var(--accent) 15%, transparent);
      color: var(--accent);
      font-size: 10px;
      font-weight: 600;
      line-height: 1.5;
      white-space: nowrap;
    }
    .gsp-empty { padding: 20px; text-align: center; color: var(--muted); font-size: 13px; }
    .ocr-source-tag {
      display: none;
      align-items: center;
      padding: 1px 6px;
      border-radius: 999px;
      background: color-mix(in srgb, var(--accent) 15%, transparent);
      color: var(--accent);
      font-size: 10px;
      font-weight: 600;
    }
    .msg.ocr-search-hit .ocr-source-tag { display: inline-flex; }

    /* index page */
    .index-page { padding-bottom: 48px; }
    .index-header {
      max-width: 980px;
      margin: 0 auto;
      padding: 26px 16px 8px;
    }
    .index-header h1 { font-size: 24px; margin-bottom: 6px; }
    .index-search { margin-top: 12px; width: min(420px, 100%); }
    .continue-banner {
      max-width: 980px;
      margin: 14px auto 0;
      padding: 0 16px;
    }
    .continue-banner a {
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 11px 14px;
      border-radius: 12px;
      border: 1px solid color-mix(in srgb, var(--accent) 40%, var(--border));
      background: color-mix(in srgb, var(--accent) 10%, var(--card));
      color: var(--text);
      box-shadow: var(--shadow);
    }
    .continue-banner a:hover { text-decoration: none; border-color: var(--accent); }
    .continue-banner .cb-title { font-weight: 600; color: var(--text); }
    .continue-banner .cb-arrow { color: var(--accent); white-space: nowrap; }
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
    .date-jump { display: flex; align-items: center; gap: 6px; flex-wrap: wrap; margin: 8px 0 10px; }
    .date-jump-label { color: var(--muted); font-size: 11px; }
    .date-chip {
      font-size: 11px;
      padding: 2px 8px;
      border-radius: 999px;
      border: 1px solid var(--border);
      background: var(--panel);
      color: var(--muted);
    }
    .date-chip:hover { border-color: var(--accent); color: var(--accent); text-decoration: none; }
    .page-list { list-style: none; padding: 0; margin: 0; display: grid; gap: 6px; }
    .page-item a {
      display: flex;
      flex-direction: column;
      gap: 3px;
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
    .page-row { display: flex; align-items: baseline; justify-content: space-between; gap: 12px; }
    .page-no { color: var(--accent); font-weight: 600; white-space: nowrap; }
    .page-meta { color: var(--muted); font-size: 12px; text-align: right; }
    .page-preview {
      color: var(--muted);
      font-size: 12px;
      overflow: hidden;
      text-overflow: ellipsis;
      white-space: nowrap;
    }

    @media (max-width: 680px) {
      .chat-window { max-width: 100%; border-left-width: 1px; border-right-width: 1px; }
      .topbar-inner { padding: 8px 10px; gap: 8px; }
      .title-block h1 { font-size: 15px; }
      .search-input { width: 160px; }
      .messages { padding: 12px 10px 30px; }
      .msg { max-width: 90%; }
      .lightbox { padding: 48px 8px 40px; }
      .lightbox-nav { padding: 0 4px; }
      .global-search-panel { top: 8px; max-height: 82vh; }
    }
    @media print {
      .topbar, .chat-footer, .back-to-top, .search-input, .copy-btn, .pager, .lightbox, .global-search-panel, .continue-banner { display: none !important; }
      body { background: #fff; }
      .chat-window { border: none; box-shadow: none; background: #fff; }
      .msg { break-inside: avoid; animation: none; }
    }
    """#

    fileprivate static let script = #"""
    (function () {
      'use strict';

      var ROOT = document.body.getAttribute('data-root') || '';
      var CONTEXT = document.body.getAttribute('data-context') || '';
      var CURRENT_REL = document.body.getAttribute('data-rel') || '';

      function storageGet(key) {
        try { return window.localStorage.getItem(key); } catch (e) { return null; }
      }
      function storageSet(key, value) {
        try { window.localStorage.setItem(key, value); } catch (e) {}
      }
      function exportBase() {
        var path = location.pathname || '';
        path = path.replace(/\/conv\/[^/]+\/part-\d+\.html$/, '');
        path = path.replace(/\/index\.html$/, '');
        return path;
      }
      function pad4(n) {
        var s = String(n);
        while (s.length < 4) s = '0' + s;
        return s;
      }
      function formatTime(ts) {
        if (!ts) return '';
        var d = new Date(ts * 1000);
        function p(n) { return (n < 10 ? '0' : '') + n; }
        return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
      }
      function escapeHTML(s) {
        return String(s == null ? '' : s)
          .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
          .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
      }

      // ---------- Lightbox (zoom + pan + download) ----------
      var lb = null, lbImg = null, lbCaption = null, lbDownload = null, lbIndex = 0, lbList = [];
      var lbScale = 1, lbX = 0, lbY = 0, lbRotation = 0, lbDragging = false, lbMoved = false, lbStartX = 0, lbStartY = 0, lbStartTx = 0, lbStartTy = 0;
      function ensureLightbox() {
        if (lb) return;
        lb = document.createElement('div');
        lb.id = 'fig-lightbox';
        lb.className = 'lightbox';
        lb.setAttribute('role', 'dialog');
        lb.setAttribute('aria-modal', 'true');
        lb.innerHTML =
          '<div class="lightbox-toolbar">' +
            '<button type="button" data-lb="zoomout" aria-label="缩小">−</button>' +
            '<button type="button" data-lb="zoomin" aria-label="放大">＋</button>' +
            '<button type="button" data-lb="prev" title="上一张（←）">‹ 上一张</button>' +
            '<button type="button" data-lb="next" title="下一张（→）">下一张 ›</button>' +
            '<button type="button" data-lb="rotateleft" title="向左旋转 90°">↺ 左转</button>' +
            '<button type="button" data-lb="rotateright" title="向右旋转 90°">↻ 右转</button>' +
            '<button type="button" data-lb="reset">复位</button>' +
            '<a class="lb-download" data-lb="download" target="_blank" rel="noopener">下载图片</a>' +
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
        lbDownload = lb.querySelector('.lb-download');
        lb.addEventListener('click', function (e) {
          var actionEl = e.target && e.target.closest ? e.target.closest('[data-lb]') : null;
          var action = actionEl ? actionEl.getAttribute('data-lb') : null;
          if (action === 'close') { closeLightbox(); return; }
          if (action === 'prev') { stepLightbox(-1); return; }
          if (action === 'next') { stepLightbox(1); return; }
          if (action === 'zoomin') { zoomLightbox(1.35); return; }
          if (action === 'zoomout') { zoomLightbox(1 / 1.35); return; }
          if (action === 'rotateleft') { rotateLightbox(-90); return; }
          if (action === 'rotateright') { rotateLightbox(90); return; }
          if (action === 'reset') { resetLightboxView(); return; }
          if (action === 'download') { return; }
          if (e.target === lb) closeLightbox();
        });
        lbImg.addEventListener('load', function () { fitLightboxImage(); });
        lbImg.addEventListener('click', function (e) {
          e.stopPropagation();
          if (lbMoved) { lbMoved = false; return; }
          if (lbScale > 1.01) resetLightboxZoom(); else setLightboxScale(2, 0, 0);
        });
        lbImg.addEventListener('dblclick', function (e) {
          e.preventDefault();
          if (lbScale > 1.01) resetLightboxZoom(); else setLightboxScale(2, 0, 0);
        });
        lbImg.addEventListener('wheel', function (e) {
          e.preventDefault();
          var factor = Math.exp(-e.deltaY * 0.0015);
          zoomLightbox(factor);
        }, { passive: false });
        lbImg.addEventListener('pointerdown', function (e) {
          if (lbScale <= 1.01) return;
          e.preventDefault();
          lbDragging = true;
          lbMoved = false;
          lbStartX = e.clientX; lbStartY = e.clientY;
          lbStartTx = lbX; lbStartTy = lbY;
          lbImg.classList.add('dragging');
          if (lbImg.setPointerCapture) { try { lbImg.setPointerCapture(e.pointerId); } catch (err) {} }
        });
        lbImg.addEventListener('pointermove', function (e) {
          if (!lbDragging) return;
          var dx = e.clientX - lbStartX, dy = e.clientY - lbStartY;
          if (Math.abs(dx) + Math.abs(dy) > 3) lbMoved = true;
          lbX = lbStartTx + dx; lbY = lbStartTy + dy;
          applyLightboxTransform();
        });
        function endDrag(e) {
          if (!lbDragging) return;
          lbDragging = false;
          lbImg.classList.remove('dragging');
          if (e && e.pointerId != null && lbImg.releasePointerCapture) {
            try { lbImg.releasePointerCapture(e.pointerId); } catch (err) {}
          }
        }
        lbImg.addEventListener('pointerup', endDrag);
        lbImg.addEventListener('pointercancel', endDrag);
      }
      function applyLightboxTransform() {
        if (!lbImg) return;
        lbImg.style.transform = 'translate(' + lbX + 'px,' + lbY + 'px) scale(' + lbScale + ') rotate(' + lbRotation + 'deg)';
        lbImg.classList.toggle('zoomed', lbScale > 1.01);
      }
      function fitLightboxImage() {
        if (!lbImg || !lb) return;
        var nw = lbImg.naturalWidth || 0, nh = lbImg.naturalHeight || 0;
        if (!nw || !nh) return;
        var rotated = ((lbRotation % 180) + 180) % 180 !== 0;
        var rw = rotated ? nh : nw, rh = rotated ? nw : nh;
        var availW = Math.max(160, window.innerWidth - 160);
        var availH = Math.max(160, window.innerHeight - 150);
        var scale = Math.min(availW / rw, availH / rh, 1);
        lbImg.style.maxWidth = 'none';
        lbImg.style.maxHeight = 'none';
        lbImg.style.width = Math.round(nw * scale) + 'px';
        lbImg.style.height = Math.round(nh * scale) + 'px';
      }
      function rotateLightbox(delta) {
        lbRotation = ((lbRotation + delta) % 360 + 360) % 360;
        lbX = 0; lbY = 0;
        fitLightboxImage();
        applyLightboxTransform();
      }
      function resetLightboxView() {
        lbRotation = 0;
        lbScale = 1; lbX = 0; lbY = 0;
        fitLightboxImage();
        applyLightboxTransform();
      }
      window.addEventListener('resize', function () {
        if (lb && lb.classList.contains('open')) fitLightboxImage();
      });
      function setLightboxScale(scale, cx, cy) {
        if (!lbImg) return;
        scale = Math.max(1, Math.min(6, scale));
        if (scale <= 1.01) { lbX = 0; lbY = 0; scale = 1; }
        lbScale = scale;
        applyLightboxTransform();
      }
      function zoomLightbox(factor) {
        setLightboxScale(lbScale * factor, 0, 0);
      }
      function resetLightboxZoom() {
        lbScale = 1; lbX = 0; lbY = 0;
        applyLightboxTransform();
      }
      function collectImages() {
        return Array.prototype.slice.call(document.querySelectorAll('.msg-image, .msg-sticker')).filter(function (el) {
          return el.getAttribute('src');
        });
      }
      function fullSrcFor(img) {
        return img.getAttribute('data-full') || img.getAttribute('src');
      }
      function openLightbox(imgEl) {
        ensureLightbox();
        lbList = collectImages();
        lbIndex = lbList.indexOf(imgEl);
        if (lbIndex < 0) { lbList = [imgEl]; lbIndex = 0; }
        lb.classList.add('open');
        document.body.style.overflow = 'hidden';
        showLightbox();
      }
      function showLightbox() {
        var img = lbList[lbIndex];
        if (!img) return;
        lbRotation = 0;
        lbScale = 1; lbX = 0; lbY = 0;
        lbImg.style.width = '';
        lbImg.style.height = '';
        lbImg.src = fullSrcFor(img);
        applyLightboxTransform();
        lbImg.alt = img.getAttribute('alt') || '图片';
        var dl = img.getAttribute('data-download') || fullSrcFor(img);
        if (lbDownload) {
          lbDownload.href = dl;
          lbDownload.setAttribute('download', '');
        }
        var alt = img.getAttribute('alt') || '图片';
        var msg = img.closest ? img.closest('.msg') : null;
        var sender = msg && msg.querySelector('.sender') ? msg.querySelector('.sender').textContent : '';
        var time = msg && msg.querySelector('time') ? msg.querySelector('time').textContent : '';
        lbCaption.textContent = alt + (sender ? ' · ' + sender : '') + (time ? ' · ' + time : '') + (lbList.length > 1 ? ' · ' + (lbIndex + 1) + ' / ' + lbList.length : '');
        var multi = lbList.length > 1;
        lb.querySelectorAll('[data-lb="prev"], [data-lb="next"]').forEach(function (b) { b.disabled = !multi; });
      }
      function stepLightbox(delta) {
        if (lbList.length < 2) return;
        lbIndex = (lbIndex + delta + lbList.length) % lbList.length;
        showLightbox();
      }
      function closeLightbox() {
        if (!lb) return;
        lb.classList.remove('open');
        if (lbImg) { lbImg.removeAttribute('src'); }
        lbRotation = 0;
        resetLightboxZoom();
        document.body.style.overflow = '';
      }

      // ---------- Copy & media click ----------
      document.addEventListener('click', function (e) {
        var t = e.target;
        if (!t || !t.closest) return;
        var img = t.closest('.msg-image, .msg-sticker');
        if (img && (!lb || !lb.classList.contains('open'))) { openLightbox(img); return; }
        var copyBtn = t.closest('.copy-btn');
        if (copyBtn) {
          var msg = copyBtn.closest('.msg');
          var text = '';
          if (msg && msg.hasAttribute('data-copy')) {
            text = msg.getAttribute('data-copy') || '';
          } else if (msg) {
            var bubble = msg.querySelector('.bubble');
            text = bubble ? (bubble.innerText || bubble.textContent || '') : '';
          }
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

      // ---------- Global full-text search (across all pages, lazy-loaded shards) ----------
      var gsp = null, gspStatus = null, gspResults = null;
      var shardLoading = {}, shardLoaded = {}, shardPending = 0, searchTimer = null, lastGlobalQuery = '';
      function ensureSearchPanel() {
        if (gsp) return;
        gsp = document.createElement('div');
        gsp.id = 'global-search-panel';
        gsp.className = 'global-search-panel';
        gsp.hidden = true;
        gsp.innerHTML = '<div class="gsp-header"><span class="gsp-status"></span><button class="gsp-close" type="button">关闭</button></div><div class="gsp-results"></div>';
        document.body.appendChild(gsp);
        gspStatus = gsp.querySelector('.gsp-status');
        gspResults = gsp.querySelector('.gsp-results');
        gsp.querySelector('.gsp-close').addEventListener('click', function () {
          gsp.hidden = true;
          lastGlobalQuery = '';
        });
      }
      function getSearchManifest() {
        var m = window.FIG_SEARCH_MANIFEST;
        if (!m || !m.conversations) return null;
        return m;
      }
      function loadAllShards(done) {
        var manifest = getSearchManifest();
        if (!manifest) { done(); return; }
        shardPending = 0;
        var shards = window.__FIG_SEARCH_SHARDS || (window.__FIG_SEARCH_SHARDS = {});
        manifest.conversations.forEach(function (conv) {
          if (shards[conv.id] || shardLoaded[conv.id] || shardLoading[conv.id]) return;
          shardLoading[conv.id] = true;
          shardPending += 1;
          var s = document.createElement('script');
          s.src = ROOT + conv.shard;
          s.async = true;
          var finish = function () {
            shardLoading[conv.id] = false;
            shardLoaded[conv.id] = true;
            shardPending -= 1;
            if (shardPending <= 0) done();
          };
          s.onload = finish;
          s.onerror = finish;
          document.head.appendChild(s);
        });
        if (shardPending === 0) done();
      }
      function escapeRegExp(s) { return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'); }
      function appendHighlighted(container, text, terms) {
        if (!terms || !terms.length) { container.textContent = text; return; }
        var pattern = new RegExp('(' + terms.map(escapeRegExp).join('|') + ')', 'gi');
        var parts = String(text).split(pattern);
        parts.forEach(function (part, idx) {
          if (!part) return;
          if (idx % 2 === 1) {
            var mark = document.createElement('mark');
            mark.textContent = part;
            container.appendChild(mark);
          } else {
            container.appendChild(document.createTextNode(part));
          }
        });
      }
      function snippetAround(text, terms) {
        if (!text) return '';
        var lower = text.toLowerCase();
        var pos = -1;
        for (var i = 0; i < terms.length; i++) {
          var p = lower.indexOf(terms[i]);
          if (p !== -1 && (pos === -1 || p < pos)) pos = p;
        }
        if (pos === -1) return text.length > 140 ? text.slice(0, 140) + '…' : text;
        var start = Math.max(0, pos - 48);
        var end = Math.min(text.length, pos + 100);
        var snippet = text.slice(start, end);
        return (start > 0 ? '…' : '') + snippet + (end < text.length ? '…' : '');
      }
      function runGlobalSearch(query) {
        var manifest = getSearchManifest();
        if (!manifest) return;
        var q = (query || '').trim().toLowerCase();
        ensureSearchPanel();
        if (!q) { gsp.hidden = true; return; }
        var terms = q.split(/\s+/).filter(Boolean);
        var shards = window.__FIG_SEARCH_SHARDS || {};
        var missingShard = manifest.conversations.some(function (c) { return !shards[c.id]; });
        if (missingShard) {
          gsp.hidden = false;
          gspStatus.textContent = '正在加载全部搜索索引…';
          gspResults.innerHTML = '<div class="gsp-empty">正在加载搜索索引…</div>';
          loadAllShards(function () {
            if (lastGlobalQuery === query) runGlobalSearch(query);
          });
          return;
        }
        var matches = [];
        manifest.conversations.forEach(function (conv) {
          var shard = shards[conv.id];
          if (!shard || !shard.messages) return;
          var convNameLower = (conv.name || '').toLowerCase();
          shard.messages.forEach(function (m) {
            // [id, page, text, sender, time, category, ocrText]
            var text = m[2] || '';
            var sender = m[3] || '';
            var ocrText = m[6] || '';
            var hay = (text + ' ' + sender + ' ' + convNameLower).toLowerCase();
            for (var i = 0; i < terms.length; i++) {
              if (hay.indexOf(terms[i]) === -1) return;
            }
            var ocrLower = ocrText.toLowerCase();
            var ocrMatch = false;
            if (ocrLower) {
              for (var j = 0; j < terms.length; j++) {
                if (ocrLower.indexOf(terms[j]) !== -1) { ocrMatch = true; break; }
              }
            }
            matches.push({
              id: m[0], page: m[1], text: text, sender: sender, time: m[4] || 0,
              category: m[5] || '', ocrText: ocrText, ocrMatch: ocrMatch, conv: conv
            });
          });
        });
        matches.sort(function (a, b) { return (b.time || 0) - (a.time || 0); });
        gsp.hidden = false;
        gspStatus.textContent = '全部导出匹配 ' + matches.length + ' 条消息' + (matches.length > 120 ? '（显示前 120 条）' : '') + ' · 按时间倒序';
        gspResults.innerHTML = '';
        if (!matches.length) {
          var empty = document.createElement('div');
          empty.className = 'gsp-empty';
          empty.textContent = '没有找到匹配消息';
          gspResults.appendChild(empty);
          return;
        }
        matches.slice(0, 120).forEach(function (m) {
          var a = document.createElement('a');
          a.className = 'gsp-item';
          if (m.conv.dir && m.page) {
            a.href = ROOT + m.conv.dir + '/part-' + pad4(m.page) + '.html#m-' + m.id;
          } else {
            a.href = '#';
          }
          var head = document.createElement('div');
          head.className = 'gsp-item-head';
          var convSpan = document.createElement('span');
          convSpan.className = 'gsp-conv';
          convSpan.textContent = m.conv.name || '会话';
          head.appendChild(convSpan);
          if (m.ocrMatch) {
            var ocrBadge = document.createElement('span');
            ocrBadge.className = 'gsp-ocr-badge';
            ocrBadge.textContent = '图片文字';
            ocrBadge.title = '匹配文字来自图片 OCR 识别';
            head.appendChild(ocrBadge);
          }
          var meta = document.createElement('span');
          meta.className = 'gsp-meta';
          meta.textContent = (m.sender ? m.sender + ' · ' : '') + formatTime(m.time) + ' · 第 ' + m.page + ' 页';
          head.appendChild(meta);
          var snippet = document.createElement('div');
          snippet.className = 'gsp-snippet';
          var snippetSource = (m.ocrMatch && m.ocrText) ? m.ocrText : (m.text || m.category);
          appendHighlighted(snippet, snippetAround(snippetSource, terms), terms);
          a.appendChild(head);
          a.appendChild(snippet);
          a.addEventListener('click', function () { gsp.hidden = true; });
          gspResults.appendChild(a);
        });
      }
      function scheduleGlobalSearch(query) {
        lastGlobalQuery = (query || '').trim();
        if (searchTimer) clearTimeout(searchTimer);
        if (!lastGlobalQuery) {
          if (gsp) gsp.hidden = true;
          return;
        }
        searchTimer = setTimeout(function () { runGlobalSearch(query); }, 180);
      }

      // ---------- Keyboard ----------
      document.addEventListener('keydown', function (e) {
        if (lb && lb.classList.contains('open')) {
          if (e.key === 'Escape') { e.preventDefault(); closeLightbox(); }
          else if (e.key === 'ArrowLeft') { e.preventDefault(); stepLightbox(-1); }
          else if (e.key === 'ArrowRight') { e.preventDefault(); stepLightbox(1); }
          else if (e.key === '+' || e.key === '=') { e.preventDefault(); zoomLightbox(1.25); }
          else if (e.key === '-') { e.preventDefault(); zoomLightbox(1 / 1.25); }
          else if (e.key === '0') { e.preventDefault(); resetLightboxView(); }
          return;
        }
        if (e.key === 'Escape' && gsp && !gsp.hidden) { gsp.hidden = true; return; }
        if (e.key === '/' && !e.target.matches('input, textarea')) {
          var s = document.getElementById('msg-search') || document.getElementById('index-search');
          if (s) { e.preventDefault(); s.focus(); }
        }
      });

      // ---------- Current page search + hook global search ----------
      var msgSearch = document.getElementById('msg-search');
      if (msgSearch) {
        var searchInfo = document.getElementById('search-info');
        var applyMsgSearch = function () {
          var q = msgSearch.value.trim().toLowerCase();
          var msgs = document.querySelectorAll('.messages .msg');
          var dividers = document.querySelectorAll('.messages .date-divider');
          var shown = 0;
          msgs.forEach(function (m) {
            if (!q) {
              m.classList.remove('hidden');
              m.classList.remove('ocr-search-hit');
              shown++;
              return;
            }
            var textHit = (m.textContent || '').toLowerCase().indexOf(q) !== -1;
            var ocr = (m.getAttribute('data-ocr') || '').toLowerCase();
            var ocrHit = !!ocr && ocr.indexOf(q) !== -1;
            var hit = textHit || ocrHit;
            m.classList.toggle('hidden', !hit);
            m.classList.toggle('ocr-search-hit', ocrHit);
            if (hit) shown++;
          });
          dividers.forEach(function (d) { d.classList.toggle('hidden', !!q); });
          if (searchInfo) {
            searchInfo.hidden = !q;
            searchInfo.textContent = q ? '本页匹配 ' + shown + ' 条消息' : '';
          }
          scheduleGlobalSearch(msgSearch.value);
        };
        msgSearch.addEventListener('input', applyMsgSearch);
      }

      // ---------- Index search + hook global search ----------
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
          scheduleGlobalSearch(idxSearch.value);
        };
        idxSearch.addEventListener('input', applyIndexSearch);
      }

      // ---------- Reading progress / continue banner / hash target ----------
      var READ_KEY = 'fig-read:' + exportBase();
      function applyHashTarget() {
        if (!location.hash || location.hash.indexOf('#m-') !== 0) return;
        var id = location.hash.slice(1);
        var el = document.getElementById(id);
        if (!el) return;
        // 先移除再强制回流，保证重复点击同一条搜索结果时闪烁动画也会重新播放。
        el.classList.remove('hash-target');
        void el.offsetWidth;
        el.classList.add('hash-target');
        setTimeout(function () { el.classList.remove('hash-target'); }, 2300);
        setTimeout(function () {
          try { el.scrollIntoView({ block: 'center', behavior: 'smooth' }); } catch (e) { el.scrollIntoView(); }
        }, 60);
      }
      window.addEventListener('hashchange', applyHashTarget);

      if (CONTEXT === 'chat' && CURRENT_REL) {
        var titleEl = document.querySelector('.title-block h1');
        var pageIdx = document.body.getAttribute('data-page-index') || '';
        var convName = titleEl ? titleEl.textContent : '';
        var saveTimer = null;
        function saveProgress() {
          var data = {
            rel: CURRENT_REL,
            scrollY: Math.round(window.scrollY || 0),
            convName: convName,
            page: Number(pageIdx || 0),
            ts: Date.now()
          };
          storageSet(READ_KEY, JSON.stringify(data));
        }
        window.addEventListener('scroll', function () {
          if (saveTimer) return;
          saveTimer = setTimeout(function () { saveTimer = null; saveProgress(); }, 500);
        }, { passive: true });
        window.addEventListener('pagehide', saveProgress);
        saveProgress();
        if (location.hash && location.hash.indexOf('#m-') === 0) {
          applyHashTarget();
        } else {
          var raw = storageGet(READ_KEY);
          if (raw) {
            try {
              var saved = JSON.parse(raw);
              if (saved && saved.rel === CURRENT_REL && saved.scrollY > 120) {
                setTimeout(function () { window.scrollTo(0, saved.scrollY); }, 80);
              }
            } catch (e) {}
          }
        }
      }
      if (CONTEXT === 'index') {
        var rawRead = storageGet(READ_KEY);
        if (rawRead) {
          try {
            var lastRead = JSON.parse(rawRead);
            if (lastRead && lastRead.rel) {
              var wrap = document.createElement('div');
              wrap.className = 'continue-banner';
              var link = document.createElement('a');
              link.href = ROOT + lastRead.rel;
              var titleSpan = document.createElement('span');
              titleSpan.className = 'cb-title';
              titleSpan.textContent = '继续上次阅读：' + (lastRead.convName || '会话') + (lastRead.page ? ' · 第 ' + lastRead.page + ' 页' : '');
              var arrow = document.createElement('span');
              arrow.className = 'cb-arrow';
              arrow.textContent = '继续阅读 →';
              link.appendChild(titleSpan);
              link.appendChild(arrow);
              wrap.appendChild(link);
              var main = document.getElementById('index-main');
              if (main && main.parentNode) main.parentNode.insertBefore(wrap, main);
            }
          } catch (e) {}
        }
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
