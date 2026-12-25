import AppKit
import AVFoundation
import AVKit
import FigCore
import SwiftUI

struct AvatarView: View {
    @EnvironmentObject private var model: AppModel
    let username: String
    let name: String
    let size: CGFloat
    var avatarSha256: String? = nil

    var body: some View {
        Group {
            if let sha = avatarSha256, let image = model.avatarImage(sha: sha) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Circle().fill(Color(nsColor: FigFormat.avatarColor(for: username)))
                    Text(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).isEmpty ? "?" : String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)))
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipped()
        .contentShape(Circle())
        .clipShape(Circle())
    }
}

private final class BubbleImageCache {
    static let shared: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 192 * 1024 * 1024
        return cache
    }()
}

private final class VideoThumbCache {
    static let shared: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()
}

private struct VideoThumbView: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Color.clear.overlay(
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                )
            } else {
                Color.black.opacity(0.15)
            }
        }
        .frame(width: 300, height: 180)
        .clipped()
        .task(id: url.path) {
            let key = ("video:" + url.path) as NSString
            if let cached = VideoThumbCache.shared.object(forKey: key) {
                image = cached
                return
            }
            let loaded = await Task.detached(priority: .utility) {
                FigImageLoader.loadDownsampled(url: url, maxPixel: 640)
            }.value
            if let loaded {
                let cost = Int(max(1, loaded.size.width * loaded.size.height * 4))
                VideoThumbCache.shared.setObject(loaded, forKey: key, cost: cost)
                image = loaded
            }
        }
    }
}

private struct BubbleImageView: View {
    let url: URL
    let maxWidth: CGFloat
    let maxHeight: CGFloat
    let onTap: () -> Void
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: maxWidth, maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
            } else if failed {
                Text("[图片无法读取]").foregroundStyle(.secondary).frame(height: 80)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.12))
                    ProgressView().controlSize(.small)
                }
                .frame(width: min(160, maxWidth), height: min(maxHeight, 120))
            }
        }
        .task(id: url.path) {
            let key = url.path as NSString
            if let cached = BubbleImageCache.shared.object(forKey: key) {
                image = cached
                return
            }
            let loaded = await Task.detached(priority: .utility) {
                FigImageLoader.loadDownsampled(url: url, maxPixel: 640)
            }.value
            if let loaded {
                let cost = Int(max(1, loaded.size.width * loaded.size.height * 4))
                BubbleImageCache.shared.setObject(loaded, forKey: key, cost: cost)
                image = loaded
            } else {
                failed = true
            }
        }
    }
}

struct MessageBubbleView: View {
    @EnvironmentObject private var model: AppModel
    let message: StoredMessage
    let conversation: Conversation
    @ObservedObject private var audioPlayer = AudioPlayerModel.shared
    @State private var showRaw = false
    @State private var flashOn = false

    private var payload: [String: Any] { FigFormat.payload(message.payloadJSON) }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if message.direction == "outgoing" { Spacer(minLength: 40) }
            if message.direction != "outgoing" && message.direction != "system" {
                AvatarView(
                    username: message.senderUsername,
                    name: senderName,
                    size: 30,
                    avatarSha256: model.avatarSha(for: message.senderUsername, conversation: conversation)
                )
            }
            VStack(alignment: message.direction == "outgoing" ? .trailing : .leading, spacing: 3) {
                if message.direction != "system" {
                    HStack(spacing: 6) {
                        if message.direction != "outgoing" {
                            Text(senderName).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(FigFormat.time(message.createTime)).font(.caption2).foregroundStyle(.tertiary)
                    }
                } else {
                    Text(FigFormat.time(message.createTime)).font(.caption2).foregroundStyle(.tertiary)
                }
                content
            }
            if message.direction == "outgoing" {
                AvatarView(
                    username: message.senderUsername,
                    name: "我",
                    size: 30,
                    avatarSha256: model.avatarSha(for: message.senderUsername, conversation: conversation)
                )
            }
            if message.direction != "outgoing" { Spacer(minLength: 40) }
        }
        .frame(maxWidth: .infinity, alignment: message.direction == "outgoing" ? .trailing : (message.direction == "system" ? .center : .leading))
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(flashOn ? Color.yellow.opacity(0.42) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange.opacity(flashOn ? 0.65 : 0), lineWidth: 1.5)
        )
        .task(id: model.flashRequest) {
            guard let request = model.flashRequest, request.messageID == message.id else {
                if flashOn { flashOn = false }
                return
            }
            // 从搜索结果定位到该消息后，背景闪烁 3 次提示匹配位置。
            for _ in 0..<3 {
                if Task.isCancelled { break }
                withAnimation(.easeInOut(duration: 0.18)) { flashOn = true }
                try? await Task.sleep(nanoseconds: 280_000_000)
                if Task.isCancelled { break }
                withAnimation(.easeInOut(duration: 0.18)) { flashOn = false }
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            if Task.isCancelled { flashOn = false }
        }
        .id(message.id)
    }

    private var senderName: String {
        if message.direction == "outgoing" { return "我" }
        if message.senderUsername.isEmpty { return "系统" }
        return model.senderDisplayName(for: message.senderUsername, conversation: conversation)
    }

    private static func dynamicColor(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private var bubbleBackground: Color {
        switch message.direction {
        case "outgoing":
            // 微信风格淡绿色气泡（#95EC69），暗色模式下压暗避免刺眼
            return Self.dynamicColor(
                light: NSColor(red: 0x95 / 255.0, green: 0xEC / 255.0, blue: 0x69 / 255.0, alpha: 1),
                dark: NSColor(red: 0x3A / 255.0, green: 0x5C / 255.0, blue: 0x38 / 255.0, alpha: 1)
            )
        case "system":
            return Color.clear
        default:
            // 对方消息：微信风格淡灰色气泡（#F2F2F2）
            return Self.dynamicColor(
                light: NSColor(red: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF2 / 255.0, alpha: 1),
                dark: NSColor(white: 0.24, alpha: 1)
            )
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            switch message.category {
            case MessageCategory.text:
                Text((payload["text"] as? String) ?? message.searchText)
                    .textSelection(.enabled)
            case MessageCategory.image:
                imageView
            case MessageCategory.voice:
                voiceView
            case MessageCategory.video:
                videoView
            case MessageCategory.file:
                fileView
            case MessageCategory.sticker:
                stickerView
            case MessageCategory.link:
                linkView
            case MessageCategory.card:
                cardView
            case MessageCategory.call:
                Text("📞 通话").foregroundStyle(.secondary).textSelection(.enabled)
            case MessageCategory.revoke:
                Text((payload["text"] as? String) ?? "撤回了一条消息").foregroundStyle(.secondary).textSelection(.enabled)
            case MessageCategory.system:
                Text((payload["text"] as? String) ?? message.searchText).foregroundStyle(.secondary).font(.callout).textSelection(.enabled)
            default:
                VStack(alignment: .leading, spacing: 4) {
                    Text("[未知消息类型 \(message.typeRaw)]").foregroundStyle(.secondary).textSelection(.enabled)
                    if let preview = payload["raw_preview"] as? String, !preview.isEmpty {
                        Text(preview).font(.caption2).foregroundStyle(.tertiary).lineLimit(3).textSelection(.enabled)
                    }
                }
            }
        }
        .padding(message.direction == "system" ? 2 : 8)
        .background(bubbleBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            if !message.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("复制文本") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.searchText, forType: .string)
                }
            }
            if let att = message.attachments.first(where: { $0.kind == "voice" && $0.status == "present" }), let url = mediaURL(att) {
                Button("在播放器窗口播放语音") { model.showAudioPreview(url: url) }
                Button("用系统默认应用打开") { model.openFile(url) }
            }
        }
    }

    // MARK: - Media views

    private func mediaURL(_ attachment: FigCore.Attachment) -> URL? {
        guard let rel = attachment.storedRelPath else { return nil }
        return model.store?.media.url(for: rel)
    }

    @ViewBuilder private var imageView: some View {
        if let att = message.attachments.first(where: { $0.kind == "image" }), (att.status == "present" || att.status == "thumb"), let url = mediaURL(att) {
            BubbleImageView(url: url, maxWidth: 280, maxHeight: 300) {
                model.showImagePreview(url: url, title: "图片预览", conversationID: conversation.id, attachmentKind: "image")
            }
        } else if let att = message.attachments.first(where: { $0.kind == "image" }), att.status == "error" {
            Text("[图片解码失败]").foregroundStyle(.secondary)
        } else {
            Text("[图片不可用（微信本地未下载）]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var stickerView: some View {
        if let att = message.attachments.first(where: { $0.kind == "sticker" }), (att.status == "present" || att.status == "thumb"), let url = mediaURL(att) {
            BubbleImageView(url: url, maxWidth: 140, maxHeight: 140) {
                model.showImagePreview(url: url, title: "表情预览", conversationID: conversation.id, attachmentKind: "sticker")
            }
        } else {
            Text("[动画表情不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var voiceView: some View {
        if let att = message.attachments.first(where: { $0.kind == "voice" }), att.status == "present", let url = mediaURL(att) {
            let key = att.id ?? message.id
            let isPlaying = audioPlayer.playingAttachmentID == key
            VStack(alignment: .leading, spacing: 4) {
                // 整个语音气泡都可点击播放（用 onTapGesture 与图片交互一致，避免 Button 在消息列表中的命中问题）
                HStack(spacing: 10) {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            if let ms = att.durationMs, ms > 0 {
                                Text("\(max(1, ms / 1000))″").font(.caption).foregroundStyle(.secondary)
                            }
                            Text("语音").font(.caption).foregroundStyle(.secondary)
                            Text(isPlaying ? "播放中…" : "点击播放")
                                .font(.caption2)
                                .foregroundStyle(isPlaying ? Color.accentColor : Color.secondary)
                        }
                        if att.transcription.isEmpty {
                            Text("（未转写）").font(.caption2).foregroundStyle(.tertiary)
                        } else {
                            Text(att.transcription).font(.callout).lineLimit(4).textSelection(.enabled)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    audioPlayer.toggle(attachmentID: key, url: url)
                }
                .help("点击播放/暂停语音")
                HStack(spacing: 10) {
                    if audioPlayer.lastErrorAttachmentID == key, let err = audioPlayer.lastError {
                        Text(err).font(.caption2).foregroundStyle(.red)
                    }
                    Text("用内置播放器打开")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .contentShape(Rectangle())
                        .onTapGesture { model.showAudioPreview(url: url) }
                        .accessibilityAddTraits(.isButton)
                    Text("用系统默认应用打开")
                        .font(.caption2)
                        .foregroundStyle(.blue)
                        .contentShape(Rectangle())
                        .onTapGesture { model.openFile(url) }
                        .accessibilityAddTraits(.isButton)
                }
            }
        } else {
            Text("[语音不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var videoView: some View {
        if let att = message.attachments.first(where: { $0.kind == "video" }), att.status == "present", let url = mediaURL(att) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    model.showVideoPreview(url: url)
                } label: {
                    ZStack {
                        if let thumb = message.attachments.first(where: { $0.role == "thumb" && $0.status == "present" && $0.storedRelPath != nil }), let thumbURL = mediaURL(thumb) {
                            VideoThumbView(url: thumbURL)
                        } else {
                            RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.15)).frame(width: 300, height: 180)
                        }
                        Image(systemName: "play.circle.fill").font(.system(size: 46)).foregroundStyle(.white.opacity(0.9))
                    }
                    .frame(width: 300, height: 180)
                    .clipped()
                    .contentShape(Rectangle())
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("点击弹出窗口播放视频")
                HStack(spacing: 10) {
                    if let ms = att.durationMs, ms > 0 { Text("时长约 \(max(1, ms))s").font(.caption2).foregroundStyle(.secondary) }
                    if let attrs = payload["attrs"] as? [String: Any], let lenStr = attrs["length"] as? String, let expected = Int64(lenStr), expected > 0, att.size < expected {
                        Text("文件可能未完整下载（\(FigFormat.bytes(att.size)) / \(FigFormat.bytes(expected))）").font(.caption2).foregroundStyle(.orange)
                    }
                    Button("用默认播放器打开") { model.openFile(url) }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        } else {
            Text("[视频不可用]").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var fileView: some View {
        let title = (payload["title"] as? String) ?? message.attachments.first?.originalName ?? "文件"
        if let att = message.attachments.first(where: { $0.kind == "file" }), att.status == "present", let url = mediaURL(att) {
            HStack(spacing: 8) {
                Image(systemName: "doc.fill").font(.title2).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(att.originalName.isEmpty ? title : att.originalName).lineLimit(2).textSelection(.enabled)
                    Text(FigFormat.bytes(att.size)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Button("打开") { model.openFile(url) }
                Button("在 Finder 中显示") { model.openURLInFinder(url) }
                    .buttonStyle(.link)
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "doc").foregroundStyle(.secondary)
                Text("\(title)（文件不可用）").foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var linkView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text((payload["title"] as? String) ?? "链接").font(.headline).textSelection(.enabled)
            let des = (payload["des"] as? String) ?? ""
            if !des.isEmpty { Text(des).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            if let urlString = payload["url"] as? String, let url = URL(string: urlString),
               let scheme = url.scheme?.lowercased(), ["http", "https", "mailto"].contains(scheme) {
                Link(urlString, destination: url).font(.caption).lineLimit(2)
            }
        }
    }

    @ViewBuilder private var cardView: some View {
        VStack(alignment: .leading, spacing: 4) {
            let parts = [
                payload["title"] as? String, payload["des"] as? String,
                payload["nickname"] as? String, payload["label"] as? String,
                payload["poiname"] as? String,
            ].compactMap { $0 }.filter { !$0.isEmpty }
            if parts.isEmpty {
                Text("[卡片消息]").foregroundStyle(.secondary)
            } else {
                ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                    Text(part).textSelection(.enabled)
                }
            }
        }
    }
}
