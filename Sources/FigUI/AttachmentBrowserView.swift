import AppKit
import FigCore
import SwiftUI

private final class AttachmentThumbnailCache {
    static let shared: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 500
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
}

private struct AttachmentThumbnailView: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.12)
                    ProgressView().controlSize(.small)
                }
            }
        }
        .frame(width: 52, height: 52)
        .clipped()
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
        .task(id: url.path) {
            let key = url.path as NSString
            if let cached = AttachmentThumbnailCache.shared.object(forKey: key) {
                image = cached
                return
            }
            let loaded = await Task.detached(priority: .utility) {
                FigImageLoader.loadDownsampled(url: url, maxPixel: 128)
            }.value
            if let loaded {
                let cost = Int(max(1, loaded.size.width * loaded.size.height * 4))
                AttachmentThumbnailCache.shared.setObject(loaded, forKey: key, cost: cost)
                image = loaded
            }
        }
    }
}

struct AttachmentBrowserView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var audioPlayer = AudioPlayerModel.shared
    @State private var scopeCurrent = false
    @State private var kindFilter = "all"
    @State private var showThumbnails = false
    @State private var searchText = ""
    @State private var items: [AttachmentWithContext] = []
    @State private var totalCount = 0
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var errorText = ""

    private let pageSize = 60
    private let kinds: [(String, String)] = [
        ("all", "全部"), ("image", "图片"), ("video", "视频"), ("voice", "语音"), ("file", "文件"), ("sticker", "表情"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("附件与媒体").font(.title3).fontWeight(.semibold)
                Text("已加载 \(items.count) / \(totalCount)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("显示图片缩略图", isOn: $showThumbnails)
                    .help("默认不加载图片缩略图以提升打开速度")
                Toggle("仅当前会话", isOn: $scopeCurrent)
                    .onChange(of: scopeCurrent) { _, _ in reload() }
                Picker("类型", selection: $kindFilter) {
                    ForEach(kinds, id: \.0) { item in
                        Text(item.1).tag(item.0)
                    }
                }
                .frame(width: 150)
                .onChange(of: kindFilter) { _, _ in reload() }
                Button("关闭") { dismiss() }
            }
            HStack(spacing: 8) {
                TextField("搜索附件（文件名 / 语音转写 / 会话名）…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { reload() }
                Button("搜索") { reload() }
                if !searchText.isEmpty {
                    Button("清除") { searchText = ""; reload() }
                }
            }
            if !errorText.isEmpty {
                Text(errorText).foregroundStyle(.red).font(.caption)
            }
            if items.isEmpty && !isLoading {
                ContentUnavailableView("没有附件", systemImage: "paperclip", description: Text("当前筛选条件下没有附件。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            attachmentRow(item)
                            Divider()
                        }
                        if hasMore {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在加载更多附件…").font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity)
                            .onAppear { loadNextPage() }
                        } else if !items.isEmpty {
                            Text("已加载全部 \(totalCount) 个附件")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .padding(.vertical, 12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(width: 800, height: 580)
        .onAppear {
            showThumbnails = UserDefaults.standard.bool(forKey: SettingsKey.attachmentShowThumbnails)
            reload()
        }
        .onChange(of: showThumbnails) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: SettingsKey.attachmentShowThumbnails)
        }
        .onDisappear { audioPlayer.stop() }
    }

    @ViewBuilder
    private func attachmentRow(_ item: AttachmentWithContext) -> some View {
        let att = item.attachment
        let usable = att.status == "present" || att.status == "thumb"
        HStack(spacing: 10) {
            mediaLeading(item)
            VStack(alignment: .leading, spacing: 2) {
                Text(title(for: att)).lineLimit(1)
                Text(subtitle(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if usable, let rel = att.storedRelPath {
                let url = model.store?.media.url(for: rel)
                if att.kind == "voice", let url {
                    Button {
                        audioPlayer.toggle(attachmentID: att.id ?? item.messageID, url: url)
                    } label: {
                        Label(audioPlayer.playingAttachmentID == (att.id ?? item.messageID) ? "暂停" : "播放", systemImage: audioPlayer.playingAttachmentID == (att.id ?? item.messageID) ? "pause.circle.fill" : "play.circle.fill")
                    }
                    .labelStyle(.titleAndIcon)
                }
                if att.kind == "image" || att.kind == "sticker", let url {
                    Button("查看大图") { showPreview(url: url, title: title(for: att)) }
                }
                if let url {
                    Button("打开") { model.openFile(url) }
                    Button("Finder") { model.openURLInFinder(url) }
                        .buttonStyle(.link)
                }
            }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func mediaLeading(_ item: AttachmentWithContext) -> some View {
        let att = item.attachment
        let usable = att.status == "present" || att.status == "thumb"
        if att.kind == "image" || att.kind == "sticker" {
            if usable, let rel = att.storedRelPath, let url = model.store?.media.url(for: rel) {
                if showThumbnails {
                    Button {
                        showPreview(url: url, title: title(for: att))
                    } label: {
                        AttachmentThumbnailView(url: url)
                    }
                    .buttonStyle(.plain)
                    .help("点击查看大图")
                } else {
                    Button {
                        showPreview(url: url, title: title(for: att))
                    } label: {
                        Image(systemName: icon(for: att.kind))
                            .font(.title3)
                            .frame(width: 52, height: 52)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("点击查看大图（勾选「显示图片缩略图」可显示缩略图）")
                }
            } else {
                Image(systemName: icon(for: att.kind)).font(.title3).frame(width: 52, height: 52)
                    .foregroundStyle(.secondary)
            }
        } else if att.kind == "voice", usable, let rel = att.storedRelPath,
                  let url = model.store?.media.url(for: rel) {
            Button {
                audioPlayer.toggle(attachmentID: att.id ?? item.messageID, url: url)
            } label: {
                Image(systemName: audioPlayer.playingAttachmentID == (att.id ?? item.messageID) ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.plain)
            .help("点击播放语音")
        } else {
            Image(systemName: icon(for: att.kind))
                .font(.title3)
                .frame(width: 52, height: 52)
                .foregroundStyle(.secondary)
        }
    }

    private func showPreview(url: URL, title: String) {
        var entries: [PreviewImageEntry] = []
        for item in items {
            let att = item.attachment
            guard (att.kind == "image" || att.kind == "sticker"),
                  (att.status == "present" || att.status == "thumb"),
                  let rel = att.storedRelPath,
                  let u = model.store?.media.url(for: rel) else { continue }
            entries.append(PreviewImageEntry(url: u, title: self.title(for: att)))
        }
        if entries.isEmpty { entries = [PreviewImageEntry(url: url, title: title)] }
        let start = entries.firstIndex(where: { $0.url.path == url.path }) ?? 0
        PreviewWindowManager.shared.showImageGallery(entries: entries, startIndex: start)
    }

    private func reload() {
        items = []
        totalCount = 0
        hasMore = true
        isLoading = false
        audioPlayer.stop()
        loadNextPage()
    }

    private func loadNextPage() {
        guard !isLoading, hasMore, let store = model.store else { return }
        isLoading = true
        let offset = items.count
        let convID = scopeCurrent ? model.selectedConversationID : nil
        let kind = kindFilter == "all" ? nil : kindFilter
        let search = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : searchText
        do {
            if offset == 0 {
                totalCount = try store.attachmentsCount(conversationID: convID, kind: kind, search: search)
            }
            let page = try store.attachments(conversationID: convID, kind: kind, search: search, limit: pageSize, offset: offset)
            if offset == 0 {
                items = page
            } else {
                items.append(contentsOf: page)
            }
            if totalCount == 0 { totalCount = items.count }
            hasMore = !page.isEmpty && items.count < totalCount
            errorText = ""
        } catch {
            errorText = "读取附件失败：\(error.localizedDescription)"
            hasMore = false
        }
        isLoading = false
    }

    private func subtitle(for item: AttachmentWithContext) -> String {
        let att = item.attachment
        var parts = [item.conversationName, FigFormat.time(item.messageTime), FigFormat.bytes(att.size)]
        if att.status == "thumb" { parts.append("缩略图") }
        else if att.status != "present" { parts.append(att.status) }
        if !att.transcription.isEmpty { parts.append("转写：\(att.transcription)") }
        return parts.joined(separator: " · ")
    }

    private func icon(for kind: String) -> String {
        switch kind {
        case "image": return "photo"
        case "video": return "video"
        case "voice": return "waveform"
        case "file": return "doc"
        case "sticker": return "face.smiling"
        default: return "paperclip"
        }
    }

    private func title(for attachment: FigCore.Attachment) -> String {
        if !attachment.originalName.isEmpty { return attachment.originalName }
        if !attachment.transcription.isEmpty { return "[语音] \(attachment.transcription)" }
        return attachment.kind
    }
}
